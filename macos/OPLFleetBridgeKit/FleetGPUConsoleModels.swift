#if os(macOS)
import Foundation
import SwiftUI

// MARK: - Navigation Tabs & Compute Tiers

public enum FleetGPUConsoleTab: String, CaseIterable, Identifiable, Codable, Sendable {
    case nodes = "nodes"
    case services = "services"
    case models = "models"
    case activity = "activity"

    public var id: String { rawValue }

    public var title: String {
        switch self {
        case .nodes: return "算力节点"
        case .services: return "AI 服务"
        case .models: return "模型与版本"
        case .activity: return "租约与任务流"
        }
    }

    public var englishSubtitle: String {
        switch self {
        case .nodes: return "Nodes"
        case .services: return "Services"
        case .models: return "Models & Versions"
        case .activity: return "Activity & Leases"
        }
    }

    public var systemImage: String {
        switch self {
        case .nodes: return "server.rack"
        case .services: return "cpu.fill"
        case .models: return "shippingbox.and.arrow.backward.fill"
        case .activity: return "waveform.path.ecg.rectangle"
        }
    }

    public var shortcutKey: Character {
        switch self {
        case .nodes: return "1"
        case .services: return "2"
        case .models: return "3"
        case .activity: return "4"
        }
    }

    public var shortcutDisplay: String {
        "⌘\(shortcutKey)"
    }
}

public enum FleetComputeTier: Int, CaseIterable, Identifiable, Codable, Comparable, Sendable {
    case tier0Local = 0
    case tier1LanCuda = 1
    case tier2HpcSlurm = 2
    case tier3CloudColab = 3

    public var id: Int { rawValue }

    public static func < (lhs: FleetComputeTier, rhs: FleetComputeTier) -> Bool {
        lhs.rawValue < rhs.rawValue
    }

    public var badgeLabel: String {
        switch self {
        case .tier0Local: return "Tier 0"
        case .tier1LanCuda: return "Tier 1"
        case .tier2HpcSlurm: return "Tier 2"
        case .tier3CloudColab: return "Tier 3"
        }
    }

    public var sectionTitle: String {
        switch self {
        case .tier0Local: return "Tier 0 · 本机即时交互（Apple Silicon）"
        case .tier1LanCuda: return "Tier 1 · 局域网共享 CUDA 池"
        case .tier2HpcSlurm: return "Tier 2 · 科研集群批处理（HPC Slurm）"
        case .tier3CloudColab: return "Tier 3 · 云端弹性突发（Colab CLI）"
        }
    }

    public var boundaryDescription: String {
        switch self {
        case .tier0Local:
            return "零网络延迟 · 统一内存 MPS/MLX 交互兜底与控制面聚合中枢"
        case .tier1LanCuda:
            return "毫秒级局域网直连 · 独占显存租约 + 空闲对端礼貌清场 + 180s 自释 + S4 休眠唤醒"
        case .tier2HpcSlurm:
            return "Thin Slurm Batch Adapter · BatchMode SSH + 状态页预检 · 1-GPU 起步，禁常驻反向隧道"
        case .tier3CloudColab:
            return "Thin Ephemeral Burst Adapter · 一次性 colab run 弹性执行，拉回产物即销毁会话"
        }
    }

    public var symbolName: String {
        switch self {
        case .tier0Local: return "macstudio.fill"
        case .tier1LanCuda: return "bolt.horizontal.circle.fill"
        case .tier2HpcSlurm: return "building.2.crop.circle.fill"
        case .tier3CloudColab: return "cloud.bolt.fill"
        }
    }
}

// MARK: - Six-State Completeness Machine

public enum FleetGPUPowerState: String, Codable, Equatable, Sendable {
    case online = "online"
    case sleeping = "sleeping"
    case offline = "offline"
    case unconfigured = "unconfigured"

    public var label: String {
        switch self {
        case .online: return "在线运行"
        case .sleeping: return "S4 休眠待命"
        case .offline: return "离线不可达"
        case .unconfigured: return "按需适配器"
        }
    }
}

public enum FleetConsoleSixState: Equatable, Sendable {
    case online(summary: String)
    case sleeping(expectedWakeSeconds: String)
    case offline(reason: String)
    case unconfiguredOrStale(lastObservedAt: String?)
    case asyncInProgress(operationTitle: String)
    case recoverableError(reason: String, suggestion: String)

    public var headline: String {
        switch self {
        case .online(let summary):
            return "在线运行 · \(summary)"
        case .sleeping(let expectedWakeSeconds):
            return "S4 深度休眠待命（预计唤醒耗时 \(expectedWakeSeconds)）"
        case .offline:
            return "节点当前离线不可达"
        case .unconfiguredOrStale(let lastObservedAt):
            if let ts = lastObservedAt, !ts.isEmpty {
                return "快照已过期（最后观测：\(ts)）"
            }
            return "尚未采集到 GPU 状态快照"
        case .asyncInProgress(let operationTitle):
            return "正在执行：\(operationTitle)"
        case .recoverableError(let reason, _):
            return reason
        }
    }

    public var detailText: String {
        switch self {
        case .online:
            return "局域网直连探针正常，支持毫秒级热模亲和选卡与空闲显存协作清场。"
        case .sleeping(let expectedWakeSeconds):
            return "当前处于低功耗 S4 休眠，常规探针采用 1.2s TCP 预检绝不误唤醒；点击「远程唤醒」发送 WoL 魔术包后约 \(expectedWakeSeconds) 恢复 CUDA 服务与端口转发。"
        case .offline(let reason):
            return reason
        case .unconfiguredOrStale(let lastObservedAt):
            if let ts = lastObservedAt, !ts.isEmpty {
                return "本地快照已超过新鲜窗口（last_observed_at: \(ts)）。点击右上角「刷新 (⌘R)」可立即穿透缓存发起并发局域网探活。"
            }
            return "未检测到 gpu_status_snapshot.json 或节点尚未配置常驻探针。点击「刷新 (⌘R)」立即生成最新运行态快照。"
        case .asyncInProgress:
            return "后台异步执行中，界面保持零阻塞响应；同节点互斥按钮已临时防重入锁定。"
        case .recoverableError(_, let suggestion):
            return suggestion
        }
    }

    public var symbolName: String {
        switch self {
        case .online: return "checkmark.circle.fill"
        case .sleeping: return "moon.zzz.fill"
        case .offline: return "wifi.exclamationmark"
        case .unconfiguredOrStale: return "clock.badge.exclamationmark"
        case .asyncInProgress: return "arrow.triangle.2.circlepath"
        case .recoverableError: return "exclamationmark.triangle.fill"
        }
    }
}

// MARK: - GPU Service, Lease & Segmented VRAM Attribution

public enum FleetGPUServiceState: String, Codable, Equatable, Sendable {
    case unloaded = "unloaded"
    case warmIdle = "warm_idle"
    case busy = "busy"

    public init(rawString: String) {
        switch rawString.trimmingCharacters(in: .whitespacesAndNewlines).lowercased() {
        case "busy": self = .busy
        case "warm_idle", "warm", "loaded": self = .warmIdle
        default: self = .unloaded
        }
    }

    public var badgeTitle: String {
        switch self {
        case .unloaded: return "未加载"
        case .warmIdle: return "热驻留"
        case .busy: return "推理忙"
        }
    }
}

public struct FleetGPUActiveLease: Codable, Equatable, Identifiable, Sendable {
    public var leaseId: String
    public var nodeId: String?
    public var nodeDisplayName: String?
    public var generation: Int
    public var nonce: String?
    public var ownerTask: String
    public var workloadClass: String
    public var priority: Int
    public var acquiredAt: String?
    public var expiresAt: String
    public var ttlRemainingSeconds: Int
    public var exclusiveNode: Bool
    public var exclusiveTags: [String]
    public var capability: String?
    public var serviceId: String?

    public var id: String { "\(nodeId ?? "node"):\(leaseId)" }

    public init(
        leaseId: String,
        nodeId: String? = nil,
        nodeDisplayName: String? = nil,
        generation: Int = 1,
        nonce: String? = nil,
        ownerTask: String,
        workloadClass: String = "foreground",
        priority: Int = 800,
        acquiredAt: String? = nil,
        expiresAt: String,
        ttlRemainingSeconds: Int,
        exclusiveNode: Bool = false,
        exclusiveTags: [String] = ["gpu-exclusive"],
        capability: String? = nil,
        serviceId: String? = nil
    ) {
        self.leaseId = leaseId
        self.nodeId = nodeId
        self.nodeDisplayName = nodeDisplayName
        self.generation = generation
        self.nonce = nonce
        self.ownerTask = ownerTask
        self.workloadClass = workloadClass
        self.priority = priority
        self.acquiredAt = acquiredAt
        self.expiresAt = expiresAt
        self.ttlRemainingSeconds = ttlRemainingSeconds
        self.exclusiveNode = exclusiveNode
        self.exclusiveTags = exclusiveTags
        self.capability = capability
        self.serviceId = serviceId
    }

    private enum CodingKeys: String, CodingKey {
        case leaseId = "lease_id"
        case nodeId = "node_id"
        case nodeDisplayName = "node_display_name"
        case generation
        case nonce
        case ownerTask = "owner_task"
        case workloadClass = "workload_class"
        case priority
        case acquiredAt = "acquired_at"
        case expiresAt = "expires_at"
        case ttlRemainingSeconds = "ttl_remaining_seconds"
        case exclusiveNode = "exclusive_node"
        case exclusiveTags = "exclusive_tags"
        case capability
        case serviceId = "service_id"
    }

    public init(from decoder: Decoder) throws {
        let c = try decoder.container(keyedBy: CodingKeys.self)
        self.leaseId = try c.decodeIfPresent(String.self, forKey: .leaseId) ?? UUID().uuidString
        self.nodeId = try c.decodeIfPresent(String.self, forKey: .nodeId)
        self.nodeDisplayName = try c.decodeIfPresent(String.self, forKey: .nodeDisplayName)
        self.generation = try c.decodeIfPresent(Int.self, forKey: .generation) ?? 1
        self.nonce = try c.decodeIfPresent(String.self, forKey: .nonce)
        self.ownerTask = try c.decodeIfPresent(String.self, forKey: .ownerTask) ?? "unknown-task"
        self.workloadClass = try c.decodeIfPresent(String.self, forKey: .workloadClass) ?? "foreground"
        self.priority = try c.decodeIfPresent(Int.self, forKey: .priority) ?? 500
        self.acquiredAt = try c.decodeIfPresent(String.self, forKey: .acquiredAt)
        self.expiresAt = try c.decodeIfPresent(String.self, forKey: .expiresAt) ?? ""
        self.ttlRemainingSeconds = try c.decodeIfPresent(Int.self, forKey: .ttlRemainingSeconds) ?? 0
        self.exclusiveNode = try c.decodeIfPresent(Bool.self, forKey: .exclusiveNode) ?? false
        self.exclusiveTags = try c.decodeIfPresent([String].self, forKey: .exclusiveTags) ?? []
        self.capability = try c.decodeIfPresent(String.self, forKey: .capability)
        self.serviceId = try c.decodeIfPresent(String.self, forKey: .serviceId)
    }

    public func liveRemainingSeconds(now: Date = Date()) -> Int {
        if let parsed = FleetGPUDateParser.parseISO8601(expiresAt) {
            return Int(parsed.timeIntervalSince(now).rounded(.down))
        }
        return ttlRemainingSeconds
    }

    public func liveElapsedSeconds(now: Date = Date()) -> Int? {
        guard let acq = acquiredAt, let parsed = FleetGPUDateParser.parseISO8601(acq) else {
            return nil
        }
        return max(0, Int(now.timeIntervalSince(parsed).rounded(.down)))
    }

    public func isExpiredOrOrphan(now: Date = Date()) -> Bool {
        liveRemainingSeconds(now: now) <= 0
    }
}

public struct FleetGPUServiceSnapshot: Codable, Equatable, Identifiable, Sendable {
    public var serviceId: String
    public var port: Int
    public var kind: String
    public var endpoint: String
    public var online: Bool
    public var state: FleetGPUServiceState
    public var busy: Bool
    public var vramUsedMiB: Int
    public var vramTypicalGB: Int
    public var idleTTLSec: Int
    public var idleTTLRemainingSec: Int?
    public var activeModel: String?
    public var runtimeVersion: String?
    public var versionDrift: Bool
    public var evictionPolicy: String

    public var id: String { serviceId }

    public init(
        serviceId: String,
        port: Int,
        kind: String,
        endpoint: String,
        online: Bool,
        state: FleetGPUServiceState,
        busy: Bool = false,
        vramUsedMiB: Int = 0,
        vramTypicalGB: Int = 4,
        idleTTLSec: Int = 180,
        idleTTLRemainingSec: Int? = nil,
        activeModel: String? = nil,
        runtimeVersion: String? = nil,
        versionDrift: Bool = false,
        evictionPolicy: String = "cooperative_http"
    ) {
        self.serviceId = serviceId
        self.port = port
        self.kind = kind
        self.endpoint = endpoint
        self.online = online
        self.state = state
        self.busy = busy
        self.vramUsedMiB = vramUsedMiB
        self.vramTypicalGB = vramTypicalGB
        self.idleTTLSec = idleTTLSec
        self.idleTTLRemainingSec = idleTTLRemainingSec
        self.activeModel = activeModel
        self.runtimeVersion = runtimeVersion
        self.versionDrift = versionDrift
        self.evictionPolicy = evictionPolicy
    }

    private enum CodingKeys: String, CodingKey {
        case serviceId = "id"
        case port, kind, endpoint, online, state, busy
        case vramUsedMiB = "vram_used_mib"
        case vramTypicalGB = "vram_typical_gb"
        case idleTTLSec = "idle_ttl_sec"
        case idleTTLRemainingSec = "idle_ttl_remaining_sec"
        case activeModel = "active_model"
        case runtimeVersion = "runtime_version"
        case versionDrift = "version_drift"
        case evictionPolicy = "eviction_policy"
    }

    public init(from decoder: Decoder) throws {
        let c = try decoder.container(keyedBy: CodingKeys.self)
        self.serviceId = try c.decodeIfPresent(String.self, forKey: .serviceId) ?? "custom"
        self.port = try c.decodeIfPresent(Int.self, forKey: .port) ?? 0
        self.kind = try c.decodeIfPresent(String.self, forKey: .kind) ?? "custom"
        self.endpoint = try c.decodeIfPresent(String.self, forKey: .endpoint) ?? ""
        self.online = try c.decodeIfPresent(Bool.self, forKey: .online) ?? false
        let rawState = try c.decodeIfPresent(String.self, forKey: .state) ?? "unloaded"
        let isBusy = try c.decodeIfPresent(Bool.self, forKey: .busy) ?? false
        self.busy = isBusy || rawState == "busy"
        self.state = self.busy ? .busy : FleetGPUServiceState(rawString: rawState)
        self.vramUsedMiB = try c.decodeIfPresent(Int.self, forKey: .vramUsedMiB) ?? 0
        self.vramTypicalGB = try c.decodeIfPresent(Int.self, forKey: .vramTypicalGB) ?? 4
        self.idleTTLSec = try c.decodeIfPresent(Int.self, forKey: .idleTTLSec) ?? 180
        self.idleTTLRemainingSec = try c.decodeIfPresent(Int.self, forKey: .idleTTLRemainingSec)
        self.activeModel = try c.decodeIfPresent(String.self, forKey: .activeModel)
        self.runtimeVersion = try c.decodeIfPresent(String.self, forKey: .runtimeVersion)
        self.versionDrift = try c.decodeIfPresent(Bool.self, forKey: .versionDrift) ?? false
        self.evictionPolicy = try c.decodeIfPresent(String.self, forKey: .evictionPolicy) ?? "cooperative_http"
    }

    public var displayTitle: String {
        switch serviceId {
        case "comfy": return "ComfyUI 图像生成"
        case "tts": return "CUDA 语音合成 (TTS)"
        case "rp-llm": return "本地角色扮演 27B LLM"
        case "immich-ml": return "Immich 视觉检索 ML"
        default: return serviceId
        }
    }

    /// Enforces Redline 2: Polite eviction is strictly clickable ONLY when warm-idle, unleased, and cooperative.
    public func politeEvictEligibility(activeLeases: [FleetGPUActiveLease], nodePower: FleetGPUPowerState) -> (canEvict: Bool, reasonTooltip: String) {
        if nodePower != .online {
            return (false, "节点当前处于\(nodePower.label)，无需卸载显存")
        }
        if evictionPolicy == "observe_and_avoid" {
            return (false, "该服务采用容器 \(idleTTLSec)s 空闲自释策略（observe_and_avoid），不执行外部强制卸载")
        }
        if busy || state == .busy {
            return (false, "服务正在执行推理任务，严禁打断忙中推理（红线 2 保护中）")
        }
        if let lease = activeLeases.first(where: { $0.serviceId == serviceId && !$0.isExpiredOrOrphan() }) {
            return (false, "当前持有活跃独占租约（\(lease.ownerTask)），受租约保护不可卸载")
        }
        if state == .unloaded {
            return (false, "当前显存已处于未加载清零态，无需重复卸载")
        }
        return (true, "向 \(displayTitle) 发送礼貌卸载钩子，安全回收热驻留显存")
    }
}

public enum FleetVRAMSegmentCategory: String, Codable, Equatable, Sendable {
    case comfy
    case tts
    case rpLLM
    case immichML
    case systemReserved
    case free

    public var label: String {
        switch self {
        case .comfy: return "ComfyUI 生图"
        case .tts: return "TTS 语音"
        case .rpLLM: return "27B LLM"
        case .immichML: return "Immich ML"
        case .systemReserved: return "系统 / 其他驻留"
        case .free: return "空闲可用"
        }
    }

    public func color(isDark: Bool) -> Color {
        switch self {
        case .comfy: return isDark ? Color(red: 0.25, green: 0.62, blue: 1.0) : .blue
        case .tts: return isDark ? Color(red: 0.20, green: 0.80, blue: 0.60) : Color(red: 0.08, green: 0.62, blue: 0.45)
        case .rpLLM: return isDark ? Color(red: 0.66, green: 0.48, blue: 0.98) : .purple
        case .immichML: return isDark ? Color(red: 0.96, green: 0.64, blue: 0.26) : Color(red: 0.88, green: 0.50, blue: 0.12)
        case .systemReserved: return isDark ? Color(red: 0.62, green: 0.65, blue: 0.72) : Color(red: 0.46, green: 0.50, blue: 0.58)
        case .free: return isDark ? Color.white.opacity(0.11) : Color.black.opacity(0.075)
        }
    }
}

public struct FleetVRAMSegment: Equatable, Identifiable, Sendable {
    public var category: FleetVRAMSegmentCategory
    public var mib: Int
    public var fraction: Double

    public var id: String { category.rawValue }
}

// MARK: - Unified Compute Node Model (Tiers 0 / 1 / 2 / 3)

public struct FleetGPUNodeSnapshot: Codable, Equatable, Identifiable, Sendable {
    public var nodeId: String
    public var logicalNodeId: String
    public var displayName: String
    public var tier: FleetComputeTier
    public var gpuApi: String
    public var gpuName: String?
    public var chipSpecSummary: String?
    public var priority: Int
    public var host: String
    public var sshTarget: String?
    public var wakeable: Bool
    public var powerState: FleetGPUPowerState
    public var vramUsedMiB: Int
    public var vramTotalMiB: Int
    public var vramFreeMiB: Int
    public var tempC: Int?
    public var cpuCores: Int?
    public var systemMemoryGB: Int?
    public var cpuUtilizationPercent: Int?
    public var memoryUtilizationPercent: Int?
    public var gpuUtilizationPercent: Int?
    public var desktopOccupied: Bool
    public var desktopOccupiedReason: String?
    public var schedulingEligibleCuda: Bool
    public var activeLeases: [FleetGPUActiveLease]
    public var services: [FleetGPUServiceSnapshot]
    public var tierNote: String?

    public var id: String { nodeId }

    public init(
        nodeId: String,
        logicalNodeId: String,
        displayName: String,
        tier: FleetComputeTier = .tier1LanCuda,
        gpuApi: String = "cuda",
        gpuName: String? = nil,
        chipSpecSummary: String? = nil,
        priority: Int = 500,
        host: String = "",
        sshTarget: String? = nil,
        wakeable: Bool = false,
        powerState: FleetGPUPowerState = .offline,
        vramUsedMiB: Int = 0,
        vramTotalMiB: Int = 0,
        vramFreeMiB: Int = 0,
        tempC: Int? = nil,
        cpuCores: Int? = nil,
        systemMemoryGB: Int? = nil,
        cpuUtilizationPercent: Int? = nil,
        memoryUtilizationPercent: Int? = nil,
        gpuUtilizationPercent: Int? = nil,
        desktopOccupied: Bool = false,
        desktopOccupiedReason: String? = nil,
        schedulingEligibleCuda: Bool? = nil,
        activeLeases: [FleetGPUActiveLease] = [],
        services: [FleetGPUServiceSnapshot] = [],
        tierNote: String? = nil
    ) {
        self.nodeId = nodeId
        self.logicalNodeId = logicalNodeId
        self.displayName = displayName
        self.tier = tier
        self.gpuApi = gpuApi
        self.gpuName = gpuName
        self.chipSpecSummary = chipSpecSummary
        self.priority = priority
        self.host = host
        self.sshTarget = sshTarget
        self.wakeable = wakeable
        self.powerState = powerState
        self.vramUsedMiB = vramUsedMiB
        self.vramTotalMiB = vramTotalMiB
        self.vramFreeMiB = vramFreeMiB
        self.tempC = tempC
        self.cpuCores = cpuCores
        self.systemMemoryGB = systemMemoryGB
        self.cpuUtilizationPercent = cpuUtilizationPercent
        self.memoryUtilizationPercent = memoryUtilizationPercent
        self.gpuUtilizationPercent = gpuUtilizationPercent
        self.desktopOccupied = desktopOccupied
        self.desktopOccupiedReason = desktopOccupiedReason
        self.schedulingEligibleCuda = schedulingEligibleCuda ?? (tier == .tier1LanCuda)
        self.activeLeases = activeLeases
        self.services = services
        self.tierNote = tierNote
    }

    private enum CodingKeys: String, CodingKey {
        case nodeId = "node_id"
        case logicalNodeId = "logical_node_id"
        case displayName = "display_name"
        case tier
        case gpuApi = "gpu_api"
        case gpuName = "gpu_name"
        case priority, host, wakeable
        case powerState = "power_state"
        case vramUsedMiB = "vram_used_mib"
        case vramTotalMiB = "vram_total_mib"
        case vramFreeMiB = "vram_free_mib"
        case tempC = "temp_c"
        case desktopOccupied = "desktop_occupied"
        case desktopOccupiedReason = "desktop_occupied_reason"
        case schedulingEligibleCuda = "scheduling_eligible_cuda"
        case activeLeases = "active_leases"
        case services
    }

    public init(from decoder: Decoder) throws {
        let c = try decoder.container(keyedBy: CodingKeys.self)
        let nid = try c.decodeIfPresent(String.self, forKey: .nodeId) ?? "gpu-node"
        self.nodeId = nid
        self.logicalNodeId = try c.decodeIfPresent(String.self, forKey: .logicalNodeId) ?? nid
        self.displayName = try c.decodeIfPresent(String.self, forKey: .displayName) ?? nid
        let rawTier = (try c.decodeIfPresent(String.self, forKey: .tier) ?? "lan").lowercased()
        switch rawTier {
        case "local", "tier0": self.tier = .tier0Local
        case "hpc", "slurm", "tier2": self.tier = .tier2HpcSlurm
        case "colab", "cloud", "tier3": self.tier = .tier3CloudColab
        default: self.tier = .tier1LanCuda
        }
        self.gpuApi = try c.decodeIfPresent(String.self, forKey: .gpuApi) ?? "cuda"
        self.gpuName = try c.decodeIfPresent(String.self, forKey: .gpuName)
        self.chipSpecSummary = nil
        self.priority = try c.decodeIfPresent(Int.self, forKey: .priority) ?? 500
        self.host = try c.decodeIfPresent(String.self, forKey: .host) ?? ""
        self.sshTarget = nil
        self.wakeable = try c.decodeIfPresent(Bool.self, forKey: .wakeable) ?? false
        let rawPower = (try c.decodeIfPresent(String.self, forKey: .powerState) ?? "offline").lowercased()
        self.powerState = FleetGPUPowerState(rawValue: rawPower) ?? .offline
        self.vramUsedMiB = max(0, try c.decodeIfPresent(Int.self, forKey: .vramUsedMiB) ?? 0)
        self.vramTotalMiB = max(0, try c.decodeIfPresent(Int.self, forKey: .vramTotalMiB) ?? 0)
        let decodedFree = try c.decodeIfPresent(Int.self, forKey: .vramFreeMiB)
        self.vramFreeMiB = max(0, decodedFree ?? max(0, self.vramTotalMiB - self.vramUsedMiB))
        self.tempC = try c.decodeIfPresent(Int.self, forKey: .tempC)
        self.cpuCores = nil
        self.systemMemoryGB = nil
        self.cpuUtilizationPercent = nil
        self.memoryUtilizationPercent = nil
        self.gpuUtilizationPercent = nil
        self.desktopOccupied = try c.decodeIfPresent(Bool.self, forKey: .desktopOccupied) ?? false
        self.desktopOccupiedReason = try c.decodeIfPresent(String.self, forKey: .desktopOccupiedReason)
        self.schedulingEligibleCuda = try c.decodeIfPresent(Bool.self, forKey: .schedulingEligibleCuda) ?? (self.tier == .tier1LanCuda)
        let resolvedDisplayName = try c.decodeIfPresent(String.self, forKey: .displayName) ?? nid
        let decodedLeases = try c.decodeIfPresent([FleetGPUActiveLease].self, forKey: .activeLeases) ?? []
        self.activeLeases = decodedLeases.map { item in
            var copy = item
            if copy.nodeId == nil { copy.nodeId = nid }
            if copy.nodeDisplayName == nil { copy.nodeDisplayName = resolvedDisplayName }
            return copy
        }
        self.services = try c.decodeIfPresent([FleetGPUServiceSnapshot].self, forKey: .services) ?? []
        self.tierNote = nil
    }

    public func encode(to encoder: Encoder) throws {
        var c = encoder.container(keyedBy: CodingKeys.self)
        try c.encode(nodeId, forKey: .nodeId)
        try c.encode(logicalNodeId, forKey: .logicalNodeId)
        try c.encode(displayName, forKey: .displayName)
        let tierText: String = switch tier {
        case .tier0Local: "local"
        case .tier1LanCuda: "lan"
        case .tier2HpcSlurm: "hpc"
        case .tier3CloudColab: "colab"
        }
        try c.encode(tierText, forKey: .tier)
        try c.encode(gpuApi, forKey: .gpuApi)
        try c.encodeIfPresent(gpuName, forKey: .gpuName)
        try c.encode(priority, forKey: .priority)
        try c.encode(host, forKey: .host)
        try c.encode(wakeable, forKey: .wakeable)
        try c.encode(powerState.rawValue, forKey: .powerState)
        try c.encode(vramUsedMiB, forKey: .vramUsedMiB)
        try c.encode(vramTotalMiB, forKey: .vramTotalMiB)
        try c.encode(vramFreeMiB, forKey: .vramFreeMiB)
        try c.encodeIfPresent(tempC, forKey: .tempC)
        try c.encode(desktopOccupied, forKey: .desktopOccupied)
        try c.encodeIfPresent(desktopOccupiedReason, forKey: .desktopOccupiedReason)
        try c.encode(schedulingEligibleCuda, forKey: .schedulingEligibleCuda)
        try c.encode(activeLeases, forKey: .activeLeases)
        try c.encode(services, forKey: .services)
    }

    public var effectiveVRAMTotalMiB: Int {
        if vramTotalMiB > 0 { return vramTotalMiB }
        if tier == .tier0Local, let mem = systemMemoryGB, mem > 0 {
            return mem * 1024
        }
        if tier == .tier1LanCuda {
            return 24_564
        }
        return 0
    }

    public var vramUsageFraction: Double {
        let total = Double(effectiveVRAMTotalMiB)
        guard total > 0 else { return 0 }
        return min(1.0, max(0.0, Double(vramUsedMiB) / total))
    }

    public var formattedVRAMSummary: String {
        let total = effectiveVRAMTotalMiB
        guard total > 0 else { return "按需分配" }
        if powerState == .sleeping {
            return String(format: "0.0 / %.0f GiB", Double(total) / 1024.0)
        }
        let usedGiB = Double(vramUsedMiB) / 1024.0
        let totalGiB = Double(total) / 1024.0
        return String(format: "%.1f / %.0f GiB", usedGiB, totalGiB)
    }

    public var hasBusyInference: Bool {
        services.contains(where: { $0.busy || $0.state == .busy })
            || activeLeases.contains(where: { !$0.isExpiredOrOrphan() })
    }

    public var evictableWarmServices: [FleetGPUServiceSnapshot] {
        guard powerState == .online, !desktopOccupied else { return [] }
        return services.filter { svc in
            svc.politeEvictEligibility(activeLeases: activeLeases, nodePower: powerState).canEvict
        }
    }

    public var primaryHolderSummary: String {
        primaryHolderSummary(now: Date())
    }

    public func primaryHolderSummary(now: Date) -> String {
        if let lease = activeLeases.first(where: { !$0.isExpiredOrOrphan(now: now) }) {
            let cap = lease.capability ?? lease.serviceId ?? "gpu"
            return "\(lease.ownerTask) · \(cap)"
        }
        if let busySvc = services.first(where: { $0.busy || $0.state == .busy }) {
            return "推理中 · \(busySvc.displayTitle)"
        }
        if desktopOccupied, powerState == .online {
            return "桌面/游戏占用避让中 · 未注册显存活跃"
        }
        let warmSvcs = services.filter { $0.state == .warmIdle }
        if !warmSvcs.isEmpty {
            return "热驻留 · " + warmSvcs.map(\.serviceId).joined(separator: " + ")
        }
        switch powerState {
        case .online:
            return tier == .tier0Local ? "统一内存在线待命" : "空闲待命 · 显存干净"
        case .sleeping:
            return "S4 深度休眠 · 支持 WoL 唤醒"
        case .offline:
            return "当前离线不可达"
        case .unconfigured:
            return tierNote ?? "薄批处理/突发 Adapter 待命"
        }
    }

    /// Computes per-AI-service proportional VRAM attribution segments for the OrbStack inspector bar.
    public var vramSegments: [FleetVRAMSegment] {
        let total = max(0, effectiveVRAMTotalMiB)
        guard total > 0 else { return [] }
        if powerState != .online {
            return [FleetVRAMSegment(category: .free, mib: total, fraction: 1.0)]
        }

        var comfyMiB = 0
        var ttsMiB = 0
        var llmMiB = 0
        var immichMiB = 0

        for svc in services {
            let mib = max(0, svc.vramUsedMiB)
            guard mib > 0 else { continue }
            switch svc.serviceId {
            case "comfy": comfyMiB += mib
            case "tts": ttsMiB += mib
            case "rp-llm": llmMiB += mib
            case "immich-ml": immichMiB += mib
            default: break
            }
        }

        let attributed = comfyMiB + ttsMiB + llmMiB + immichMiB
        let clampedUsed = min(total, max(vramUsedMiB, attributed))
        let systemMiB = max(0, clampedUsed - attributed)
        let freeMiB = max(0, total - clampedUsed)

        var raw: [(FleetVRAMSegmentCategory, Int)] = []
        if comfyMiB > 0 { raw.append((.comfy, comfyMiB)) }
        if ttsMiB > 0 { raw.append((.tts, ttsMiB)) }
        if llmMiB > 0 { raw.append((.rpLLM, llmMiB)) }
        if immichMiB > 0 { raw.append((.immichML, immichMiB)) }
        if systemMiB > 0 { raw.append((.systemReserved, systemMiB)) }
        if freeMiB > 0 || raw.isEmpty { raw.append((.free, max(freeMiB, raw.isEmpty ? total : 0))) }

        let denom = Double(max(1, raw.reduce(0) { $0 + $1.1 }))
        return raw.map { category, mib in
            FleetVRAMSegment(category: category, mib: mib, fraction: Double(mib) / denom)
        }
    }
}

// MARK: - v2.2 Dynamic Balance Zone & Cooperative Auto-Yield Models

public struct FleetGPUDemandTicket: Codable, Equatable, Identifiable, Sendable {
    public var ticketId: String
    public var capability: String
    public var serviceId: String
    public var priority: Int
    public var ownerTask: String
    public var requestedNode: String
    public var createdAt: String?
    public var expiresAt: String

    public var id: String { ticketId }

    public init(
        ticketId: String,
        capability: String,
        serviceId: String,
        priority: Int = 850,
        ownerTask: String = "",
        requestedNode: String = "auto",
        createdAt: String? = nil,
        expiresAt: String = ""
    ) {
        self.ticketId = ticketId
        self.capability = capability
        self.serviceId = serviceId
        self.priority = priority
        self.ownerTask = ownerTask
        self.requestedNode = requestedNode
        self.createdAt = createdAt
        self.expiresAt = expiresAt
    }

    private enum CodingKeys: String, CodingKey {
        case ticketId = "ticket_id"
        case capability
        case serviceId = "service_id"
        case priority
        case ownerTask = "owner_task"
        case requestedNode = "requested_node"
        case createdAt = "created_at"
        case expiresAt = "expires_at"
    }

    public init(from decoder: Decoder) throws {
        let c = try decoder.container(keyedBy: CodingKeys.self)
        self.ticketId = try c.decodeIfPresent(String.self, forKey: .ticketId) ?? UUID().uuidString
        self.capability = try c.decodeIfPresent(String.self, forKey: .capability) ?? ""
        self.serviceId = try c.decodeIfPresent(String.self, forKey: .serviceId) ?? "custom"
        self.priority = try c.decodeIfPresent(Int.self, forKey: .priority) ?? 500
        self.ownerTask = try c.decodeIfPresent(String.self, forKey: .ownerTask) ?? ""
        self.requestedNode = try c.decodeIfPresent(String.self, forKey: .requestedNode) ?? "auto"
        self.createdAt = try c.decodeIfPresent(String.self, forKey: .createdAt)
        self.expiresAt = try c.decodeIfPresent(String.self, forKey: .expiresAt) ?? ""
    }

    public func liveRemainingSeconds(now: Date = Date()) -> Int? {
        guard let parsed = FleetGPUDateParser.parseISO8601(expiresAt) else { return nil }
        return max(0, Int(parsed.timeIntervalSince(now).rounded(.down)))
    }
}

public struct FleetGPUYieldDirective: Codable, Equatable, Identifiable, Sendable {
    public var serviceId: String
    public var heldCards: Int
    public var targetMaxCards: Int
    public var yieldNodes: [String]
    public var retainNodes: [String]
    public var yieldMode: String
    public var waitingServices: [String]
    public var waitingCapabilities: [String]

    public var id: String { serviceId }

    public init(
        serviceId: String,
        heldCards: Int,
        targetMaxCards: Int,
        yieldNodes: [String],
        retainNodes: [String] = [],
        yieldMode: String,
        waitingServices: [String] = [],
        waitingCapabilities: [String] = []
    ) {
        self.serviceId = serviceId
        self.heldCards = heldCards
        self.targetMaxCards = targetMaxCards
        self.yieldNodes = yieldNodes
        self.retainNodes = retainNodes
        self.yieldMode = yieldMode
        self.waitingServices = waitingServices
        self.waitingCapabilities = waitingCapabilities
    }

    private enum CodingKeys: String, CodingKey {
        case serviceId = "service_id"
        case heldCards = "held_cards"
        case targetMaxCards = "target_max_cards"
        case yieldNodes = "yield_nodes"
        case retainNodes = "retain_nodes"
        case yieldMode = "yield_mode"
        case waitingServices = "waiting_services"
        case waitingCapabilities = "waiting_capabilities"
    }

    public init(from decoder: Decoder) throws {
        let c = try decoder.container(keyedBy: CodingKeys.self)
        self.serviceId = try c.decodeIfPresent(String.self, forKey: .serviceId) ?? "tts"
        self.heldCards = try c.decodeIfPresent(Int.self, forKey: .heldCards) ?? 1
        self.targetMaxCards = try c.decodeIfPresent(Int.self, forKey: .targetMaxCards) ?? 1
        self.yieldNodes = try c.decodeIfPresent([String].self, forKey: .yieldNodes) ?? []
        self.retainNodes = try c.decodeIfPresent([String].self, forKey: .retainNodes) ?? []
        self.yieldMode = try c.decodeIfPresent(String.self, forKey: .yieldMode) ?? "scale_down_to_one"
        self.waitingServices = try c.decodeIfPresent([String].self, forKey: .waitingServices) ?? []
        self.waitingCapabilities = try c.decodeIfPresent([String].self, forKey: .waitingCapabilities) ?? []
    }

    public var modeBadgeLabel: String {
        switch yieldMode {
        case "scale_down_to_one":
            return "多卡缩容 \(heldCards)→\(targetMaxCards)"
        case "single_card_turn_yield":
            return "单卡切片礼让 1 回合"
        default:
            return "弹性避让"
        }
    }
}

public struct FleetGPUBalanceZoneSnapshot: Codable, Equatable, Sendable {
    public var active: Bool
    public var reservedLanes: Int
    public var onlineGPUCount: Int
    public var freeOnlineGPUCount: Int
    public var waitingServices: [String]
    public var waitingCapabilities: [String]
    public var yieldMode: String?
    public var targetMaxCards: Int?
    public var yieldNodes: [String]
    public var directives: [String: FleetGPUYieldDirective]

    public init(
        active: Bool = false,
        reservedLanes: Int = 0,
        onlineGPUCount: Int = 0,
        freeOnlineGPUCount: Int = 0,
        waitingServices: [String] = [],
        waitingCapabilities: [String] = [],
        yieldMode: String? = nil,
        targetMaxCards: Int? = nil,
        yieldNodes: [String] = [],
        directives: [String: FleetGPUYieldDirective] = [:]
    ) {
        self.active = active
        self.reservedLanes = reservedLanes
        self.onlineGPUCount = onlineGPUCount
        self.freeOnlineGPUCount = freeOnlineGPUCount
        self.waitingServices = waitingServices
        self.waitingCapabilities = waitingCapabilities
        self.yieldMode = yieldMode
        self.targetMaxCards = targetMaxCards
        self.yieldNodes = yieldNodes
        self.directives = directives
    }

    private enum CodingKeys: String, CodingKey {
        case active
        case reservedLanes = "reserved_lanes"
        case onlineGPUCount = "online_gpu_count"
        case freeOnlineGPUCount = "free_online_gpu_count"
        case waitingServices = "waiting_services"
        case waitingCapabilities = "waiting_capabilities"
        case yieldMode = "yield_mode"
        case targetMaxCards = "target_max_cards"
        case yieldNodes = "yield_nodes"
        case directives
    }

    public init(from decoder: Decoder) throws {
        let c = try decoder.container(keyedBy: CodingKeys.self)
        self.active = try c.decodeIfPresent(Bool.self, forKey: .active) ?? false
        self.reservedLanes = try c.decodeIfPresent(Int.self, forKey: .reservedLanes) ?? 0
        self.onlineGPUCount = try c.decodeIfPresent(Int.self, forKey: .onlineGPUCount) ?? 0
        self.freeOnlineGPUCount = try c.decodeIfPresent(Int.self, forKey: .freeOnlineGPUCount) ?? 0
        self.waitingServices = try c.decodeIfPresent([String].self, forKey: .waitingServices) ?? []
        self.waitingCapabilities = try c.decodeIfPresent([String].self, forKey: .waitingCapabilities) ?? []
        self.yieldMode = try c.decodeIfPresent(String.self, forKey: .yieldMode)
        self.targetMaxCards = try c.decodeIfPresent(Int.self, forKey: .targetMaxCards)
        self.yieldNodes = try c.decodeIfPresent([String].self, forKey: .yieldNodes) ?? []
        self.directives = try c.decodeIfPresent([String: FleetGPUYieldDirective].self, forKey: .directives) ?? [:]
    }
}

public struct FleetGPUSnapshotDocument: Codable, Equatable, Sendable {
    public var schema: String
    public var controller: String
    public var observedAt: String
    public var snapshotSource: String
    public var snapshotAgeMs: Int
    public var nodes: [FleetGPUNodeSnapshot]
    public var waitingDemand: [FleetGPUDemandTicket]
    public var balanceZone: FleetGPUBalanceZoneSnapshot?

    public init(
        schema: String = "opl_fleet_gpu_status.v1",
        controller: String = "local-controller",
        observedAt: String = "",
        snapshotSource: String = "cache",
        snapshotAgeMs: Int = 0,
        nodes: [FleetGPUNodeSnapshot] = [],
        waitingDemand: [FleetGPUDemandTicket] = [],
        balanceZone: FleetGPUBalanceZoneSnapshot? = nil
    ) {
        self.schema = schema
        self.controller = controller
        self.observedAt = observedAt
        self.snapshotSource = snapshotSource
        self.snapshotAgeMs = snapshotAgeMs
        self.nodes = nodes
        self.waitingDemand = waitingDemand
        self.balanceZone = balanceZone
    }

    private enum CodingKeys: String, CodingKey {
        case schema, controller
        case observedAt = "observed_at"
        case snapshotSource = "snapshot_source"
        case snapshotAgeMs = "snapshot_age_ms"
        case nodes
        case waitingDemand = "waiting_demand"
        case balanceZone = "balance_zone"
    }

    private enum GatewayCodingKeys: String, CodingKey {
        case gpuNodes = "gpu_nodes"
    }

    public init(from decoder: Decoder) throws {
        let c = try decoder.container(keyedBy: CodingKeys.self)
        self.schema = try c.decodeIfPresent(String.self, forKey: .schema) ?? "opl_fleet_gpu_status.v1"
        self.controller = try c.decodeIfPresent(String.self, forKey: .controller) ?? "local-controller"
        self.observedAt = try c.decodeIfPresent(String.self, forKey: .observedAt) ?? ""
        self.snapshotAgeMs = try c.decodeIfPresent(Int.self, forKey: .snapshotAgeMs) ?? 0
        if let directNodes = try c.decodeIfPresent([FleetGPUNodeSnapshot].self, forKey: .nodes) {
            self.nodes = directNodes
            self.snapshotSource = try c.decodeIfPresent(String.self, forKey: .snapshotSource) ?? "cache"
        } else {
            let gw = try decoder.container(keyedBy: GatewayCodingKeys.self)
            self.nodes = try gw.decodeIfPresent([FleetGPUNodeSnapshot].self, forKey: .gpuNodes) ?? []
            self.snapshotSource = try c.decodeIfPresent(String.self, forKey: .snapshotSource) ?? "gateway"
        }
        self.waitingDemand = try c.decodeIfPresent([FleetGPUDemandTicket].self, forKey: .waitingDemand) ?? []
        self.balanceZone = try c.decodeIfPresent(FleetGPUBalanceZoneSnapshot.self, forKey: .balanceZone)
    }

    public func isStale(now: Date = Date(), maxAgeSeconds: TimeInterval = 45) -> Bool {
        guard let date = FleetGPUDateParser.parseISO8601(observedAt) else { return true }
        return now.timeIntervalSince(date) > maxAgeSeconds
    }

    public func formattedObservedAge(now: Date = Date()) -> String {
        guard let date = FleetGPUDateParser.parseISO8601(observedAt) else {
            return observedAt.isEmpty ? "未观测" : observedAt
        }
        let sec = max(0, Int(now.timeIntervalSince(date).rounded()))
        if sec < 3 { return "刚刚" }
        if sec < 60 { return "\(sec)s 前" }
        if sec < 3600 { return "\(sec / 60)m\(sec % 60)s 前" }
        return "\(sec / 3600)h 前"
    }
}

// MARK: - Logical Capabilities Matrix Models (Tab 2)

public struct FleetCapabilitySpec: Codable, Equatable, Sendable {
    public var serviceId: String
    public var minVramGB: Int
    public var allowedTiers: [String]
    public var defaultModelRef: String?
    public var paramsProfile: String?
    public var allowCloudFallback: Bool

    public init(
        serviceId: String,
        minVramGB: Int = 8,
        allowedTiers: [String] = ["lan", "local"],
        defaultModelRef: String? = nil,
        paramsProfile: String? = nil,
        allowCloudFallback: Bool = false
    ) {
        self.serviceId = serviceId
        self.minVramGB = minVramGB
        self.allowedTiers = allowedTiers
        self.defaultModelRef = defaultModelRef
        self.paramsProfile = paramsProfile
        self.allowCloudFallback = allowCloudFallback
    }

    private enum CodingKeys: String, CodingKey {
        case serviceId = "service_id"
        case minVramGB = "min_vram_gb"
        case allowedTiers = "allowed_tiers"
        case defaultModelRef = "default_model_ref"
        case paramsProfile = "params_profile"
        case allowCloudFallback = "allow_cloud_fallback"
    }

    public init(from decoder: Decoder) throws {
        let c = try decoder.container(keyedBy: CodingKeys.self)
        self.serviceId = try c.decodeIfPresent(String.self, forKey: .serviceId) ?? "comfy"
        self.minVramGB = try c.decodeIfPresent(Int.self, forKey: .minVramGB) ?? 8
        self.allowedTiers = try c.decodeIfPresent([String].self, forKey: .allowedTiers) ?? ["lan"]
        self.defaultModelRef = try c.decodeIfPresent(String.self, forKey: .defaultModelRef)
        self.paramsProfile = try c.decodeIfPresent(String.self, forKey: .paramsProfile)
        self.allowCloudFallback = try c.decodeIfPresent(Bool.self, forKey: .allowCloudFallback) ?? false
    }
}

public struct FleetCapabilitiesDocument: Codable, Equatable, Sendable {
    public var schema: String
    public var capabilities: [String: FleetCapabilitySpec]

    public init(schema: String = "opl_fleet_capabilities.v1", capabilities: [String: FleetCapabilitySpec] = [:]) {
        self.schema = schema
        self.capabilities = capabilities
    }
}

public struct FleetCapabilityDeploymentCell: Equatable, Identifiable, Sendable {
    public var nodeId: String
    public var nodeDisplayName: String
    public var powerState: FleetGPUPowerState
    public var service: FleetGPUServiceSnapshot
    public var activeLease: FleetGPUActiveLease?
    public var canPoliteEvict: Bool
    public var evictTooltip: String

    public var id: String { "\(nodeId):\(service.serviceId)" }
}

public struct FleetCapabilityMatrixItem: Equatable, Identifiable, Sendable {
    public var capabilityId: String
    public var spec: FleetCapabilitySpec
    public var deployments: [FleetCapabilityDeploymentCell]

    public var id: String { capabilityId }

    public var title: String {
        switch capabilityId {
        case "image.anime_nsfw": return "二次元插画生成"
        case "image.realistic_nsfw": return "写实摄影级图像生成"
        case "image.edit_nsfw": return "多模态指令修图与重绘"
        case "tts.zh": return "中文高拟真语音合成"
        case "llm.rp_local": return "本地私有 27B 角色对话"
        case "immich-ml": return "相册语义与人脸向量索引"
        case "photo.restore": return "老照片修复与上色"
        default: return capabilityId
        }
    }

    public var symbolName: String {
        switch capabilityId {
        case "image.anime_nsfw": return "paintbrush.pointed.fill"
        case "image.realistic_nsfw": return "camera.aperture"
        case "image.edit_nsfw": return "wand.and.stars"
        case "tts.zh": return "waveform.badge.mic"
        case "llm.rp_local": return "bubble.left.and.text.bubble.right.fill"
        case "immich-ml": return "photo.stack.fill"
        case "photo.restore": return "sparkles.rectangle.stack.fill"
        default: return "cpu"
        }
    }

    public var aggregateStatus: FleetGPUServiceState {
        if deployments.contains(where: { $0.service.state == .busy || $0.service.busy }) {
            return .busy
        }
        if deployments.contains(where: { $0.service.state == .warmIdle }) {
            return .warmIdle
        }
        return .unloaded
    }
}

// MARK: - Models & Runtime Alignment Matrix Models (Tab 3)

public enum FleetNodeModelAlignmentState: String, Codable, Equatable, Sendable {
    case aligned = "aligned"
    case drifted = "drifted"
    case prunableLegacy = "prunable_legacy"
    case sleepingPending = "sleeping"
    case unreachable = "unreachable"

    public var label: String {
        switch self {
        case .aligned: return "已对齐"
        case .drifted: return "权重缺失/漂移"
        case .prunableLegacy: return "含可清理旧版"
        case .sleepingPending: return "休眠待检"
        case .unreachable: return "离线待检"
        }
    }
}

public struct FleetModelNodeCheckDetail: Codable, Equatable, Identifiable, Sendable {
    public var nodeId: String
    public var nodeDisplayName: String
    public var status: FleetNodeModelAlignmentState
    public var missingFiles: [String]
    public var mismatchedFiles: [String]
    public var deprecatedFiles: [String]

    public var id: String { nodeId }

    public init(
        nodeId: String,
        nodeDisplayName: String,
        status: FleetNodeModelAlignmentState,
        missingFiles: [String] = [],
        mismatchedFiles: [String] = [],
        deprecatedFiles: [String] = []
    ) {
        self.nodeId = nodeId
        self.nodeDisplayName = nodeDisplayName
        self.status = status
        self.missingFiles = missingFiles
        self.mismatchedFiles = mismatchedFiles
        self.deprecatedFiles = deprecatedFiles
    }
}

public struct FleetModelAlignmentRow: Equatable, Identifiable, Sendable {
    public var modelRef: String
    public var lockedVersion: String
    public var serviceId: String
    public var capabilities: [String]
    public var targetGroups: [String]
    public var fileCount: Int
    public var totalBytes: Int64
    public var runtimeSummary: String
    public var nodeStates: [FleetModelNodeCheckDetail]
    public var upstreamRepo: String?
    public var upstreamAvailableVersion: String?
    public var upstreamUpdateAvailable: Bool

    public var id: String { modelRef }

    public var formattedTotalSize: String {
        guard totalBytes > 0 else { return "运行时托管" }
        let gib = Double(totalBytes) / (1024.0 * 1024.0 * 1024.0)
        if gib >= 1.0 {
            return String(format: "%.2f GiB", gib)
        }
        let mib = Double(totalBytes) / (1024.0 * 1024.0)
        return String(format: "%.0f MiB", mib)
    }

    public var prunableDeprecatedCount: Int {
        nodeStates.reduce(0) { $0 + $1.deprecatedFiles.count }
    }

    public var hasDrift: Bool {
        nodeStates.contains { $0.status == .drifted }
    }
}

public struct FleetRuntimeBaselineSummary: Equatable, Sendable {
    public var comfyUIVersion: String
    public var pytorchVersion: String
    public var idleUnloadPluginSummary: String
    public var immichBaselineSummary: String
    public var renderdVersion: String
    public var allOnlineAligned: Bool

    public init(
        comfyUIVersion: String = "0.50.0",
        pytorchVersion: String = "2.7.0+cu128",
        idleUnloadPluginSummary: String = "opl_idle_unload · 180s 自释就绪",
        immichBaselineSummary: String = "WORKERS=1 · TTL=120s · ARENA=false",
        renderdVersion: String = "0.9.0",
        allOnlineAligned: Bool = true
    ) {
        self.comfyUIVersion = comfyUIVersion
        self.pytorchVersion = pytorchVersion
        self.idleUnloadPluginSummary = idleUnloadPluginSummary
        self.immichBaselineSummary = immichBaselineSummary
        self.renderdVersion = renderdVersion
        self.allOnlineAligned = allOnlineAligned
    }
}

// MARK: - Activity & Dispatch Runs Models (Tab 4)

public enum FleetDispatchSchedulingTag: String, Equatable, Sendable {
    case warmHit = "warm_hit"
    case cooperativeEvict = "cooperative_evict"
    case wolWake = "wol_wake"
    case directDispatch = "direct"

    public var badgeTitle: String {
        switch self {
        case .warmHit: return "热模命中 +300"
        case .cooperativeEvict: return "空闲协作清场"
        case .wolWake: return "WoL 唤醒调度"
        case .directDispatch: return "常规直投"
        }
    }

    public var symbolName: String {
        switch self {
        case .warmHit: return "flame.fill"
        case .cooperativeEvict: return "sparkles"
        case .wolWake: return "bolt.fill"
        case .directDispatch: return "arrow.right.circle.fill"
        }
    }
}

public struct FleetCoreRunRecord: Codable, Equatable, Identifiable, Sendable {
    public var runId: String
    public var executedOn: String
    public var originCarrier: String?
    public var originContext: String?
    public var routeChannel: String?
    public var commandSummary: String
    public var status: String
    public var startedAt: String
    public var finishedAt: String?
    public var durationMs: Int?
    public var setupMs: Int?
    public var wakeMs: Int?
    public var exitCode: Int?
    public var woken: Bool
    public var fallback: Bool
    public var timedOut: Bool
    public var taskCategory: String?
    public var warmHit: Bool?
    public var evictedServices: [String]?
    public var capability: String?

    public var id: String { runId }

    public init(
        runId: String,
        executedOn: String,
        originCarrier: String? = nil,
        originContext: String? = nil,
        routeChannel: String? = nil,
        commandSummary: String,
        status: String,
        startedAt: String,
        finishedAt: String? = nil,
        durationMs: Int? = nil,
        setupMs: Int? = nil,
        wakeMs: Int? = nil,
        exitCode: Int? = nil,
        woken: Bool = false,
        fallback: Bool = false,
        timedOut: Bool = false,
        taskCategory: String? = nil,
        warmHit: Bool? = nil,
        evictedServices: [String]? = nil,
        capability: String? = nil
    ) {
        self.runId = runId
        self.executedOn = executedOn
        self.originCarrier = originCarrier
        self.originContext = originContext
        self.routeChannel = routeChannel
        self.commandSummary = commandSummary
        self.status = status
        self.startedAt = startedAt
        self.finishedAt = finishedAt
        self.durationMs = durationMs
        self.setupMs = setupMs
        self.wakeMs = wakeMs
        self.exitCode = exitCode
        self.woken = woken
        self.fallback = fallback
        self.timedOut = timedOut
        self.taskCategory = taskCategory
        self.warmHit = warmHit
        self.evictedServices = evictedServices
        self.capability = capability
    }

    private enum CodingKeys: String, CodingKey {
        case runId = "run_id"
        case executedOn = "executed_on"
        case originCarrier = "origin_carrier"
        case originContext = "origin_context"
        case routeChannel = "route_channel"
        case commandSummary = "command_summary"
        case status
        case startedAt = "started_at"
        case finishedAt = "finished_at"
        case durationMs = "duration_ms"
        case setupMs = "setup_ms"
        case wakeMs = "wake_ms"
        case exitCode = "exit_code"
        case woken, fallback
        case timedOut = "timed_out"
        case taskCategory = "task_category"
        case warmHit = "warm_hit"
        case evictedServices = "evicted_services"
        case capability
    }

    public init(from decoder: Decoder) throws {
        let c = try decoder.container(keyedBy: CodingKeys.self)
        self.runId = try c.decodeIfPresent(String.self, forKey: .runId) ?? UUID().uuidString
        self.executedOn = try c.decodeIfPresent(String.self, forKey: .executedOn) ?? "local"
        self.originCarrier = try c.decodeIfPresent(String.self, forKey: .originCarrier)
        self.originContext = try c.decodeIfPresent(String.self, forKey: .originContext)
        self.routeChannel = try c.decodeIfPresent(String.self, forKey: .routeChannel)
        self.commandSummary = try c.decodeIfPresent(String.self, forKey: .commandSummary) ?? ""
        self.status = try c.decodeIfPresent(String.self, forKey: .status) ?? "completed"
        self.startedAt = try c.decodeIfPresent(String.self, forKey: .startedAt) ?? ""
        self.finishedAt = try c.decodeIfPresent(String.self, forKey: .finishedAt)
        self.durationMs = try c.decodeIfPresent(Int.self, forKey: .durationMs)
        self.setupMs = try c.decodeIfPresent(Int.self, forKey: .setupMs)
        self.wakeMs = try c.decodeIfPresent(Int.self, forKey: .wakeMs)
        self.exitCode = try c.decodeIfPresent(Int.self, forKey: .exitCode)
        self.woken = try c.decodeIfPresent(Bool.self, forKey: .woken) ?? false
        self.fallback = try c.decodeIfPresent(Bool.self, forKey: .fallback) ?? false
        self.timedOut = try c.decodeIfPresent(Bool.self, forKey: .timedOut) ?? false
        self.taskCategory = try c.decodeIfPresent(String.self, forKey: .taskCategory)
        self.warmHit = try c.decodeIfPresent(Bool.self, forKey: .warmHit)
        self.evictedServices = try c.decodeIfPresent([String].self, forKey: .evictedServices)
        self.capability = try c.decodeIfPresent(String.self, forKey: .capability)
    }

    public var schedulingTag: FleetDispatchSchedulingTag {
        if let evicted = evictedServices, !evicted.isEmpty {
            return .cooperativeEvict
        }
        if commandSummary.contains("gpu evict") || commandSummary.contains("evicted") {
            return .cooperativeEvict
        }
        if warmHit == true || commandSummary.contains("warm_hit") {
            return .warmHit
        }
        if woken || (wakeMs ?? 0) > 0 {
            return .wolWake
        }
        return .directDispatch
    }

    public var isGPURelated: Bool {
        if warmHit != nil || capability != nil || !(evictedServices ?? []).isEmpty {
            return true
        }
        let lower = commandSummary.lowercased()
        return lower.contains("cap ")
            || lower.contains("gpu ")
            || lower.contains("comfy")
            || lower.contains("tts")
            || lower.contains("voxcpm")
            || lower.contains("breeze")
            || lower.contains("cuda")
            || (taskCategory?.lowercased().contains("gpu") == true)
    }

    public var terminalStateLabel: String {
        if timedOut || status == "timed_out" { return "超时" }
        switch status.lowercased() {
        case "started", "running": return "运行中"
        case "completed", "ok", "acquired":
            if let code = exitCode, code != 0 { return "退出码 \(code)" }
            return "已完成"
        case "busy": return "繁忙顺延"
        case "failed", "error": return exitCode.map { "失败 (\($0))" } ?? "失败"
        default: return status
        }
    }

    public var formattedLatency: String {
        guard let ms = durationMs, ms >= 0 else { return "—" }
        if ms < 1000 { return "\(ms) ms" }
        let sec = Double(ms) / 1000.0
        if sec < 60 { return String(format: "%.2f s", sec) }
        return String(format: "%.1f m", sec / 60.0)
    }

    public func matchesSearch(_ rawQuery: String) -> Bool {
        let q = rawQuery.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
        guard !q.isEmpty else { return true }
        let haystack = [
            runId,
            executedOn,
            originCarrier ?? "",
            originContext ?? "",
            routeChannel ?? "",
            commandSummary,
            status,
            terminalStateLabel,
            schedulingTag.badgeTitle,
            capability ?? "",
        ].joined(separator: " ").lowercased()
        return haystack.contains(q)
    }
}

public struct FleetCoreRunsEnvelope: Codable, Equatable, Sendable {
    public var count: Int
    public var runs: [FleetCoreRunRecord]

    public init(count: Int = 0, runs: [FleetCoreRunRecord] = []) {
        self.count = count
        self.runs = runs
    }
}

public struct FleetConsoleLogEntry: Equatable, Identifiable, Sendable {
    public var id: UUID
    public var timestamp: Date
    public var title: String
    public var commandLabel: String
    public var durationMs: Int
    public var succeeded: Bool
    public var detail: String

    public init(
        id: UUID = UUID(),
        timestamp: Date = Date(),
        title: String,
        commandLabel: String,
        durationMs: Int,
        succeeded: Bool,
        detail: String
    ) {
        self.id = id
        self.timestamp = timestamp
        self.title = title
        self.commandLabel = commandLabel
        self.durationMs = durationMs
        self.succeeded = succeeded
        self.detail = detail
    }
}

// MARK: - ISO-8601 Helper

public enum FleetGPUDateParser {
    public static func parseISO8601(_ raw: String) -> Date? {
        let trimmed = raw.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty else { return nil }
        let f1 = ISO8601DateFormatter()
        f1.formatOptions = [.withInternetDateTime, .withFractionalSeconds]
        if let d = f1.date(from: trimmed) { return d }
        let f2 = ISO8601DateFormatter()
        f2.formatOptions = [.withInternetDateTime]
        return f2.date(from: trimmed)
    }
}

// MARK: - Privacy-Clean Generic Showcase Fixtures (Previews & XCTests Only)

public enum FleetGPUConsoleSampleData {
    /// Generates 100% generic open-source sample data with zero private hostnames, LAN/Tailnet IPs, or user paths.
    public static func makeShowcaseSnapshot(now: Date = Date()) -> (
        snapshot: FleetGPUSnapshotDocument,
        capabilities: [String: FleetCapabilitySpec],
        models: [FleetModelAlignmentRow],
        runtimeBaseline: FleetRuntimeBaselineSummary,
        runs: [FleetCoreRunRecord],
        logs: [FleetConsoleLogEntry]
    ) {
        let iso = ISO8601DateFormatter()
        iso.formatOptions = [.withInternetDateTime]
        let nowStr = iso.string(from: now)
        let expActive = iso.string(from: now.addingTimeInterval(214))
        let acqActive = iso.string(from: now.addingTimeInterval(-86))
        let expOrphan = iso.string(from: now.addingTimeInterval(-18))
        let acqOrphan = iso.string(from: now.addingTimeInterval(-318))

        let activeLease = FleetGPUActiveLease(
            leaseId: "lease-8f42c1a9",
            nodeId: "cuda-ws-primary",
            nodeDisplayName: "CUDA Workstation A",
            generation: 14,
            nonce: "a91c04ef1120b7d3",
            ownerTask: "image-batch-storyboard-04",
            workloadClass: "foreground",
            priority: 850,
            acquiredAt: acqActive,
            expiresAt: expActive,
            ttlRemainingSeconds: 214,
            exclusiveNode: false,
            exclusiveTags: ["gpu-exclusive"],
            capability: "image.anime_nsfw",
            serviceId: "comfy"
        )

        let orphanLease = FleetGPUActiveLease(
            leaseId: "lease-orphan-02b7",
            nodeId: "cuda-node-secondary",
            nodeDisplayName: "CUDA Compact Node B",
            generation: 11,
            nonce: "c03d9912fe4410aa",
            ownerTask: "tts-voiceover-ep19-stale",
            workloadClass: "background",
            priority: 450,
            acquiredAt: acqOrphan,
            expiresAt: expOrphan,
            ttlRemainingSeconds: -18,
            exclusiveNode: false,
            exclusiveTags: ["gpu-exclusive"],
            capability: "tts.zh",
            serviceId: "tts"
        )

        let tier0Mac = FleetGPUNodeSnapshot(
            nodeId: "ctrl-apple-silicon",
            logicalNodeId: "ws-local-mps",
            displayName: "Studio M-Pro Controller",
            tier: .tier0Local,
            gpuApi: "metal",
            gpuName: "Apple Silicon Unified GPU (MPS / MLX)",
            chipSpecSummary: "16-Core CPU · 40-Core GPU · 64 GB Unified Memory",
            priority: 950,
            host: "localhost",
            sshTarget: nil,
            wakeable: false,
            powerState: .online,
            vramUsedMiB: 14_848,
            vramTotalMiB: 65_536,
            vramFreeMiB: 50_688,
            tempC: 44,
            cpuCores: 16,
            systemMemoryGB: 64,
            cpuUtilizationPercent: 18,
            memoryUtilizationPercent: 42,
            gpuUtilizationPercent: 12,
            activeLeases: [],
            services: [
                FleetGPUServiceSnapshot(
                    serviceId: "comfy",
                    port: 28189,
                    kind: "diffusion",
                    endpoint: "localhost:28189",
                    online: true,
                    state: .unloaded,
                    busy: false,
                    vramUsedMiB: 0,
                    vramTypicalGB: 10,
                    idleTTLSec: 180,
                    runtimeVersion: "0.50.0",
                    evictionPolicy: "cooperative_http"
                ),
            ],
            tierNote: "常驻舰队主控与本地 MPS 零延迟应急兜底"
        )

        let tier1Primary = FleetGPUNodeSnapshot(
            nodeId: "cuda-ws-primary",
            logicalNodeId: "ws-cuda-a",
            displayName: "CUDA Workstation A",
            tier: .tier1LanCuda,
            gpuApi: "cuda",
            gpuName: "NVIDIA GeForce RTX 4090 (24 GB)",
            chipSpecSummary: "32-Core x86_64 · 64 GB DDR5 · RTX 4090 24 GB",
            priority: 850,
            host: "cuda-ws-a.local",
            sshTarget: "operator@cuda-ws-a.local",
            wakeable: true,
            powerState: .online,
            vramUsedMiB: 17_820,
            vramTotalMiB: 24_564,
            vramFreeMiB: 6_744,
            tempC: 63,
            cpuCores: 32,
            systemMemoryGB: 64,
            cpuUtilizationPercent: 34,
            memoryUtilizationPercent: 48,
            gpuUtilizationPercent: 78,
            activeLeases: [activeLease],
            services: [
                FleetGPUServiceSnapshot(
                    serviceId: "comfy",
                    port: 28189,
                    kind: "diffusion",
                    endpoint: "cuda-ws-a.local:28189",
                    online: true,
                    state: .busy,
                    busy: true,
                    vramUsedMiB: 10_640,
                    vramTypicalGB: 10,
                    idleTTLSec: 180,
                    idleTTLRemainingSec: nil,
                    activeModel: "wai-illustrious-sdxl@v16-dmd2",
                    runtimeVersion: "0.50.0",
                    evictionPolicy: "cooperative_http"
                ),
                FleetGPUServiceSnapshot(
                    serviceId: "tts",
                    port: 18940,
                    kind: "tts",
                    endpoint: "cuda-ws-a.local:18940",
                    online: true,
                    state: .warmIdle,
                    busy: false,
                    vramUsedMiB: 5_480,
                    vramTypicalGB: 6,
                    idleTTLSec: 180,
                    idleTTLRemainingSec: 132,
                    activeModel: "breeze-tts-2@v3.0.0",
                    runtimeVersion: "3.0.0",
                    evictionPolicy: "cooperative_http"
                ),
                FleetGPUServiceSnapshot(
                    serviceId: "rp-llm",
                    port: 8080,
                    kind: "llm",
                    endpoint: "cuda-ws-a.local:8080",
                    online: false,
                    state: .unloaded,
                    busy: false,
                    vramUsedMiB: 0,
                    vramTypicalGB: 20,
                    idleTTLSec: 180,
                    evictionPolicy: "systemd_stop"
                ),
                FleetGPUServiceSnapshot(
                    serviceId: "immich-ml",
                    port: 3003,
                    kind: "ml_index",
                    endpoint: "cuda-ws-a.local:3003",
                    online: true,
                    state: .unloaded,
                    busy: false,
                    vramUsedMiB: 320,
                    vramTypicalGB: 4,
                    idleTTLSec: 120,
                    runtimeVersion: "1.131.3",
                    evictionPolicy: "observe_and_avoid"
                ),
            ]
        )

        let tier1Secondary = FleetGPUNodeSnapshot(
            nodeId: "cuda-node-secondary",
            logicalNodeId: "ws-cuda-b",
            displayName: "CUDA Compact Node B",
            tier: .tier1LanCuda,
            gpuApi: "cuda",
            gpuName: "NVIDIA GeForce RTX 3090 (24 GB)",
            chipSpecSummary: "24-Core x86_64 · 64 GB DDR4 · RTX 3090 24 GB",
            priority: 550,
            host: "cuda-node-b.local",
            sshTarget: "operator@cuda-node-b.local",
            wakeable: true,
            powerState: .sleeping,
            vramUsedMiB: 0,
            vramTotalMiB: 24_576,
            vramFreeMiB: 24_576,
            tempC: nil,
            cpuCores: 24,
            systemMemoryGB: 64,
            activeLeases: [orphanLease],
            services: [
                FleetGPUServiceSnapshot(
                    serviceId: "comfy",
                    port: 28189,
                    kind: "diffusion",
                    endpoint: "cuda-node-b.local:28189",
                    online: false,
                    state: .unloaded,
                    vramTypicalGB: 10,
                    evictionPolicy: "cooperative_http"
                ),
                FleetGPUServiceSnapshot(
                    serviceId: "tts",
                    port: 18940,
                    kind: "tts",
                    endpoint: "cuda-node-b.local:18940",
                    online: false,
                    state: .unloaded,
                    vramTypicalGB: 6,
                    evictionPolicy: "cooperative_http"
                ),
            ]
        )

        let tier2Hpc = FleetGPUNodeSnapshot(
            nodeId: "tier2-hpc-slurm",
            logicalNodeId: "hpc-slurm",
            displayName: "Research Slurm Cluster",
            tier: .tier2HpcSlurm,
            gpuApi: "cuda",
            gpuName: "16× A100 / RTX 3090 + 96 GB PPU Pool",
            chipSpecSummary: "Slurm Batch Queue · >24 GB 大显存批处理队列",
            priority: 300,
            host: "slurm-login.internal",
            sshTarget: "researcher@slurm-login.internal",
            wakeable: false,
            powerState: .unconfigured,
            vramUsedMiB: 0,
            vramTotalMiB: 81_920,
            vramFreeMiB: 81_920,
            tierNote: "Thin Slurm Batch Adapter · 空闲 6 卡可投递（1-GPU 起步，拉回产物即释）"
        )

        let tier3Colab = FleetGPUNodeSnapshot(
            nodeId: "tier3-cloud-colab",
            logicalNodeId: "colab-burst",
            displayName: "Cloud Colab Burst Runner",
            tier: .tier3CloudColab,
            gpuApi: "cuda",
            gpuName: "Ephemeral L4 / A100 / H100 Runtime",
            chipSpecSummary: "google-colab-cli · colab run 一次性弹性会话",
            priority: 150,
            host: "ephemeral-colab",
            wakeable: false,
            powerState: .unconfigured,
            vramUsedMiB: 0,
            vramTotalMiB: 40_960,
            vramFreeMiB: 40_960,
            tierNote: "Thin Ephemeral Burst Adapter · 本地与集群均不可达时按需突发执行"
        )

        let sampleTicket = FleetGPUDemandTicket(
            ticketId: "wait-cap-img-01",
            capability: "image.anime_nsfw",
            serviceId: "comfy",
            priority: 850,
            ownerTask: "tavern-scene-illustrate-09",
            requestedNode: "auto",
            createdAt: iso.string(from: now.addingTimeInterval(-6)),
            expiresAt: iso.string(from: now.addingTimeInterval(39))
        )

        let sampleDirective = FleetGPUYieldDirective(
            serviceId: "tts",
            heldCards: 2,
            targetMaxCards: 1,
            yieldNodes: ["cuda-node-secondary"],
            retainNodes: ["cuda-ws-primary"],
            yieldMode: "scale_down_to_one",
            waitingServices: ["comfy"],
            waitingCapabilities: ["image.anime_nsfw"]
        )

        let sampleBalanceZone = FleetGPUBalanceZoneSnapshot(
            active: true,
            reservedLanes: 1,
            onlineGPUCount: 2,
            freeOnlineGPUCount: 0,
            waitingServices: ["comfy"],
            waitingCapabilities: ["image.anime_nsfw"],
            yieldMode: "scale_down_to_one",
            targetMaxCards: 1,
            yieldNodes: ["cuda-node-secondary"],
            directives: ["tts": sampleDirective]
        )

        let snapshot = FleetGPUSnapshotDocument(
            schema: "opl_fleet_gpu_status.v1",
            controller: "ctrl-apple-silicon",
            observedAt: nowStr,
            snapshotSource: "cache",
            snapshotAgeMs: 420,
            nodes: [tier0Mac, tier1Primary, tier1Secondary, tier2Hpc, tier3Colab],
            waitingDemand: [sampleTicket],
            balanceZone: sampleBalanceZone
        )

        let capabilities: [String: FleetCapabilitySpec] = [
            "image.anime_nsfw": FleetCapabilitySpec(
                serviceId: "comfy",
                minVramGB: 10,
                allowedTiers: ["lan", "local"],
                defaultModelRef: "wai-illustrious-sdxl@v16-dmd2",
                paramsProfile: "fast_dmd2_6step",
                allowCloudFallback: false
            ),
            "image.realistic_nsfw": FleetCapabilitySpec(
                serviceId: "comfy",
                minVramGB: 12,
                allowedTiers: ["lan", "local"],
                defaultModelRef: "chroma1-hd@v1",
                paramsProfile: "chroma_realistic",
                allowCloudFallback: false
            ),
            "image.edit_nsfw": FleetCapabilitySpec(
                serviceId: "comfy",
                minVramGB: 12,
                allowedTiers: ["lan", "local"],
                defaultModelRef: "qwen-rapid-aio-nsfw@v23",
                paramsProfile: "qwen_rapid_4step",
                allowCloudFallback: false
            ),
            "tts.zh": FleetCapabilitySpec(
                serviceId: "tts",
                minVramGB: 6,
                allowedTiers: ["lan", "local"],
                defaultModelRef: "breeze-tts-2@v3.0.0",
                paramsProfile: "breeze_bf16_sdpa",
                allowCloudFallback: false
            ),
            "llm.rp_local": FleetCapabilitySpec(
                serviceId: "rp-llm",
                minVramGB: 18,
                allowedTiers: ["lan", "local"],
                defaultModelRef: "rp-local-27b@q4_k_m",
                paramsProfile: "context_16k",
                allowCloudFallback: false
            ),
            "immich-ml": FleetCapabilitySpec(
                serviceId: "immich-ml",
                minVramGB: 4,
                allowedTiers: ["lan"],
                defaultModelRef: "immich-clip-buffalo_l@v1.131",
                paramsProfile: "ttl_120s_arena_off",
                allowCloudFallback: false
            ),
            "photo.restore": FleetCapabilitySpec(
                serviceId: "comfy",
                minVramGB: 6,
                allowedTiers: ["lan", "local"],
                defaultModelRef: "codeformer-ddcolor@v1",
                paramsProfile: "restore_colorize",
                allowCloudFallback: false
            ),
        ]

        let models: [FleetModelAlignmentRow] = [
            FleetModelAlignmentRow(
                modelRef: "wai-illustrious-sdxl@v16-dmd2",
                lockedVersion: "16.0+dmd2-fp16",
                serviceId: "comfy",
                capabilities: ["image.anime_nsfw"],
                targetGroups: ["gpu-cuda", "apple-mps"],
                fileCount: 2,
                totalBytes: 7_331_895_274,
                runtimeSummary: "ComfyUI 0.50.0 · PyTorch 2.7.0+cu128 · IdleTTL 180s",
                nodeStates: [
                    FleetModelNodeCheckDetail(
                        nodeId: "cuda-ws-primary",
                        nodeDisplayName: "CUDA Workstation A",
                        status: .prunableLegacy,
                        deprecatedFiles: ["checkpoints/waiIllustriousSDXL_v140.safetensors"]
                    ),
                    FleetModelNodeCheckDetail(
                        nodeId: "cuda-node-secondary",
                        nodeDisplayName: "CUDA Compact Node B",
                        status: .sleepingPending
                    ),
                    FleetModelNodeCheckDetail(
                        nodeId: "ctrl-apple-silicon",
                        nodeDisplayName: "Studio M-Pro Controller",
                        status: .aligned
                    ),
                ],
                upstreamRepo: "WAI-NSFW-illustrious-SDXL",
                upstreamAvailableVersion: nil,
                upstreamUpdateAvailable: false
            ),
            FleetModelAlignmentRow(
                modelRef: "chroma1-hd@v1",
                lockedVersion: "1.0-hybrid-large-rev2",
                serviceId: "comfy",
                capabilities: ["image.realistic_nsfw"],
                targetGroups: ["gpu-cuda"],
                fileCount: 3,
                totalBytes: 14_686_024_485,
                runtimeSummary: "ComfyUI 0.50.0 · FP8 Scaled Hybrid",
                nodeStates: [
                    FleetModelNodeCheckDetail(
                        nodeId: "cuda-ws-primary",
                        nodeDisplayName: "CUDA Workstation A",
                        status: .aligned
                    ),
                    FleetModelNodeCheckDetail(
                        nodeId: "cuda-node-secondary",
                        nodeDisplayName: "CUDA Compact Node B",
                        status: .sleepingPending
                    ),
                ],
                upstreamRepo: "lodestones/Chroma",
                upstreamAvailableVersion: "1.1-hybrid-preview",
                upstreamUpdateAvailable: true
            ),
            FleetModelAlignmentRow(
                modelRef: "qwen-rapid-aio-nsfw@v23",
                lockedVersion: "23.0-fp8-4step",
                serviceId: "comfy",
                capabilities: ["image.edit_nsfw"],
                targetGroups: ["gpu-cuda"],
                fileCount: 1,
                totalBytes: 11_842_104_320,
                runtimeSummary: "ComfyUI 0.50.0 · Rapid 4-Step Edit",
                nodeStates: [
                    FleetModelNodeCheckDetail(
                        nodeId: "cuda-ws-primary",
                        nodeDisplayName: "CUDA Workstation A",
                        status: .drifted,
                        missingFiles: ["diffusion_models/Qwen-Rapid-AIO-NSFW-v23.safetensors"]
                    ),
                    FleetModelNodeCheckDetail(
                        nodeId: "cuda-node-secondary",
                        nodeDisplayName: "CUDA Compact Node B",
                        status: .sleepingPending
                    ),
                ],
                upstreamRepo: "Qwen-Rapid-AIO",
                upstreamAvailableVersion: nil,
                upstreamUpdateAvailable: false
            ),
            FleetModelAlignmentRow(
                modelRef: "breeze-tts-2@v3.0.0",
                lockedVersion: "3.0.0-bf16-sdpa",
                serviceId: "tts",
                capabilities: ["tts.zh"],
                targetGroups: ["gpu-cuda"],
                fileCount: 2,
                totalBytes: 4_812_400_128,
                runtimeSummary: "opl-tts-cuda 3.0.0 · IdleTTL 180s",
                nodeStates: [
                    FleetModelNodeCheckDetail(
                        nodeId: "cuda-ws-primary",
                        nodeDisplayName: "CUDA Workstation A",
                        status: .aligned
                    ),
                    FleetModelNodeCheckDetail(
                        nodeId: "cuda-node-secondary",
                        nodeDisplayName: "CUDA Compact Node B",
                        status: .sleepingPending
                    ),
                ],
                upstreamRepo: "VoxCPM / Breeze-TTS",
                upstreamAvailableVersion: nil,
                upstreamUpdateAvailable: false
            ),
            FleetModelAlignmentRow(
                modelRef: "rp-local-27b@q4_k_m",
                lockedVersion: "27b-instruct-q4_k_m",
                serviceId: "rp-llm",
                capabilities: ["llm.rp_local"],
                targetGroups: ["gpu-cuda", "apple-mps"],
                fileCount: 1,
                totalBytes: 16_940_220_416,
                runtimeSummary: "llama.cpp server · Context 16k · 切离即停",
                nodeStates: [
                    FleetModelNodeCheckDetail(
                        nodeId: "cuda-ws-primary",
                        nodeDisplayName: "CUDA Workstation A",
                        status: .aligned
                    ),
                    FleetModelNodeCheckDetail(
                        nodeId: "ctrl-apple-silicon",
                        nodeDisplayName: "Studio M-Pro Controller",
                        status: .aligned
                    ),
                ],
                upstreamRepo: nil,
                upstreamAvailableVersion: nil,
                upstreamUpdateAvailable: false
            ),
        ]

        let runtimeBaseline = FleetRuntimeBaselineSummary(
            comfyUIVersion: "0.50.0",
            pytorchVersion: "2.7.0+cu128",
            idleUnloadPluginSummary: "opl_idle_unload · 180s L1 自释已启用",
            immichBaselineSummary: "WORKERS=1 · TTL=120s · ARENA=false",
            renderdVersion: "0.9.0",
            allOnlineAligned: false
        )

        let runs: [FleetCoreRunRecord] = [
            FleetCoreRunRecord(
                runId: "cap-acq-91e40b",
                executedOn: "cuda-ws-primary",
                originCarrier: "opl-image-lab",
                originContext: "image-storyboard",
                routeChannel: "lan",
                commandSummary: "opl-fleet cap acquire image.anime_nsfw --owner-task image-batch-storyboard-04 (warm_hit +300)",
                status: "completed",
                startedAt: iso.string(from: now.addingTimeInterval(-86)),
                finishedAt: iso.string(from: now.addingTimeInterval(-85)),
                durationMs: 42,
                exitCode: 0,
                warmHit: true,
                capability: "image.anime_nsfw"
            ),
            FleetCoreRunRecord(
                runId: "cap-acq-77c21a",
                executedOn: "cuda-ws-primary",
                originCarrier: "opl-autocast",
                originContext: "voice-synth",
                routeChannel: "lan",
                commandSummary: "opl-fleet cap acquire tts.zh --on-busy failover (evicted idle comfy -> 32 MiB)",
                status: "completed",
                startedAt: iso.string(from: now.addingTimeInterval(-420)),
                finishedAt: iso.string(from: now.addingTimeInterval(-419)),
                durationMs: 890,
                exitCode: 0,
                warmHit: false,
                evictedServices: ["comfy"],
                capability: "tts.zh"
            ),
            FleetCoreRunRecord(
                runId: "rc-run-55a90f",
                executedOn: "cuda-node-secondary",
                originCarrier: "opl-tavern-lab",
                originContext: "scene-illustrate",
                routeChannel: "lan",
                commandSummary: "opl-fleet cap acquire image.realistic_nsfw --allow-wake",
                status: "completed",
                startedAt: iso.string(from: now.addingTimeInterval(-1840)),
                finishedAt: iso.string(from: now.addingTimeInterval(-1801)),
                durationMs: 38_420,
                wakeMs: 36_100,
                exitCode: 0,
                woken: true,
                capability: "image.realistic_nsfw"
            ),
            FleetCoreRunRecord(
                runId: "rc-run-31d08c",
                executedOn: "ctrl-apple-silicon",
                originCarrier: "codex",
                originContext: "opl-flow",
                routeChannel: "local",
                commandSummary: "cargo test --manifest-path native/opl-fleet-core/Cargo.toml",
                status: "completed",
                startedAt: iso.string(from: now.addingTimeInterval(-2600)),
                finishedAt: iso.string(from: now.addingTimeInterval(-2596)),
                durationMs: 3_410,
                exitCode: 0
            ),
        ]

        let logs: [FleetConsoleLogEntry] = [
            FleetConsoleLogEntry(
                timestamp: now.addingTimeInterval(-15),
                title: "并发局域网显存快照刷新完成",
                commandLabel: "opl-fleet-core gpu status --fresh",
                durationMs: 48,
                succeeded: true,
                detail: "探测 2 台 Tier 1 CUDA 节点 + 1 台 Tier 0 控制中枢（1 在线 · 1 S4 休眠，零误唤醒）。"
            ),
            FleetConsoleLogEntry(
                timestamp: now.addingTimeInterval(-120),
                title: "声明式模型锁对齐巡检完成",
                commandLabel: "opl-fleet model sync --check",
                durationMs: 312,
                succeeded: true,
                detail: "锁定 5 组模型基线：发现 1 项待同步权重、1 项可清理旧版 v14 权重、1 项上游预览版本待人工审阅。"
            ),
        ]

        return (snapshot, capabilities, models, runtimeBaseline, runs, logs)
    }
}
#endif
