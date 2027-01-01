#if os(macOS)
import AppKit
import Foundation
import SwiftUI

@MainActor
public final class FleetGPUConsoleStore: ObservableObject {
    public static let shared = FleetGPUConsoleStore()

    // MARK: - Navigation & Filter State

    @Published public var selectedTab: FleetGPUConsoleTab = .nodes
    @Published public var selectedNodeId: String?
    @Published public var selectedCapabilityId: String?
    @Published public var selectedModelRef: String?
    @Published public var searchQuery: String = ""
    @Published public var searchFocusToken: Int = 0
    @Published public var activityFilter: ActivityQuickFilter = .all
    @Published public var isLogDrawerExpanded: Bool = false

    // MARK: - Confirmation Dialog Targets

    @Published public var pendingPruneConfirmation: Bool = false
    @Published public var pendingLeaseReleaseTarget: FleetGPUActiveLease?

    // MARK: - Live Snapshot & Domain State

    @Published public private(set) var snapshot: FleetGPUSnapshotDocument?
    @Published public private(set) var capabilitiesMap: [String: FleetCapabilitySpec] = [:]
    @Published public private(set) var modelRows: [FleetModelAlignmentRow] = []
    @Published public private(set) var runtimeBaseline = FleetRuntimeBaselineSummary()
    @Published public private(set) var recentRuns: [FleetCoreRunRecord] = []
    @Published public private(set) var logs: [FleetConsoleLogEntry] = []
    @Published public private(set) var inFlightActions: Set<String> = []
    @Published public private(set) var recoverableError: (reason: String, suggestion: String)?
    @Published public private(set) var statusBannerMessage: String?

    public enum ActivityQuickFilter: String, CaseIterable, Identifiable, Sendable {
        case all = "all"
        case gpuOnly = "gpu"
        case activeOnly = "active"
        case attentionOnly = "attention"

        public var id: String { rawValue }

        public var title: String {
            switch self {
            case .all: return "全部流水"
            case .gpuOnly: return "GPU 调度"
            case .activeOnly: return "运行中"
            case .attentionOnly: return "异常/顺延"
            }
        }
    }

    private let isStaticFixtureMode: Bool
    private var isConsoleWindowVisible = false
    private var isConsoleWindowMiniaturized = false
    private var isPopoverFleetVisible = false
    private var pollTimer: Timer?
    private var lastSnapshotMtime: Date?
    private var lastModelsReloadAt: Date = .distantPast
    private var latestHostPayload: FleetHostSlotPayload?
    private var snapshotRequestGeneration: UInt64 = 0
    private var appliedSnapshotGeneration: UInt64 = 0

    internal func nextSnapshotRequestGeneration() -> UInt64 {
        snapshotRequestGeneration &+= 1
        return snapshotRequestGeneration
    }

    @discardableResult
    internal func applySnapshotIfCurrent(
        generation: UInt64,
        document: FleetGPUSnapshotDocument,
        capabilities: [String: FleetCapabilitySpec] = [:],
        hostPayload: FleetHostSlotPayload? = nil
    ) -> Bool {
        guard generation >= appliedSnapshotGeneration else { return false }
        appliedSnapshotGeneration = generation
        let effectiveHost = hostPayload ?? latestHostPayload
        self.snapshot = Self.enrichSnapshotWithTiers(raw: document, hostPayload: effectiveHost)
        if !capabilities.isEmpty {
            self.capabilitiesMap = capabilities
        }
        ensureValidSelections()
        return true
    }

    public init() {
        self.isStaticFixtureMode = false
    }

    /// Deterministic fixture initializer for XCTests, offscreen screenshot audits, and SwiftUI Previews.
    public init(
        fixtureSnapshot: FleetGPUSnapshotDocument?,
        capabilities: [String: FleetCapabilitySpec] = [:],
        models: [FleetModelAlignmentRow] = [],
        runtimeBaseline: FleetRuntimeBaselineSummary = FleetRuntimeBaselineSummary(),
        runs: [FleetCoreRunRecord] = [],
        logs: [FleetConsoleLogEntry] = [],
        initialTab: FleetGPUConsoleTab = .nodes,
        recoverableError: (reason: String, suggestion: String)? = nil,
        inFlightActions: Set<String> = []
    ) {
        self.isStaticFixtureMode = true
        self.snapshot = fixtureSnapshot
        self.capabilitiesMap = capabilities
        self.modelRows = models
        self.runtimeBaseline = runtimeBaseline
        self.recentRuns = runs
        self.logs = logs
        self.selectedTab = initialTab
        self.recoverableError = recoverableError
        self.inFlightActions = inFlightActions
        self.selectedNodeId = fixtureSnapshot?.nodes.first(where: { $0.tier == .tier1LanCuda })?.nodeId
            ?? fixtureSnapshot?.nodes.first?.nodeId
        self.selectedCapabilityId = Self.orderedCapabilityIds(from: capabilities).first
        self.selectedModelRef = models.first?.modelRef
    }

    // MARK: - Lifecycle & Zero-Overhead Timer Pause (SE-R4)

    public var isPollingActive: Bool {
        pollTimer != nil
    }

    public func setConsoleWindowVisibility(visible: Bool, miniaturized: Bool = false) {
        isConsoleWindowVisible = visible
        isConsoleWindowMiniaturized = miniaturized
        reconcilePollingLifecycle()
        if visible && !miniaturized && !isStaticFixtureMode {
            Task { @MainActor in
                await reloadFastSnapshot(forceDecode: true)
                if Date().timeIntervalSince(lastModelsReloadAt) > 20 {
                    await refreshModelsAndRuns(checkUpstream: false)
                }
            }
        }
    }

    public func setPopoverFleetVisibility(_ visible: Bool) {
        isPopoverFleetVisible = visible
        reconcilePollingLifecycle()
        if visible && !isStaticFixtureMode {
            Task { @MainActor in
                await reloadFastSnapshot(forceDecode: false)
            }
        }
    }

    public func syncHostPayload(_ host: FleetHostSlotPayload?) {
        guard latestHostPayload != host else { return }
        latestHostPayload = host
        guard !isStaticFixtureMode, let current = snapshot else { return }
        self.snapshot = Self.enrichSnapshotWithTiers(raw: current, hostPayload: host)
        ensureValidSelections()
    }

    private func reconcilePollingLifecycle() {
        guard !isStaticFixtureMode else { return }
        let shouldPoll = (isConsoleWindowVisible && !isConsoleWindowMiniaturized) || isPopoverFleetVisible
        if shouldPoll && pollTimer == nil {
            pollTimer = Timer.scheduledTimer(withTimeInterval: 3.0, repeats: true) { [weak self] _ in
                Task { @MainActor [weak self] in
                    await self?.reloadFastSnapshot(forceDecode: false)
                }
            }
        } else if !shouldPoll, let timer = pollTimer {
            timer.invalidate()
            pollTimer = nil
        }
    }

    // MARK: - Computed Projections for Four Tabs & Popover

    public var allNodes: [FleetGPUNodeSnapshot] {
        snapshot?.nodes ?? []
    }

    public func activeWaitingDemandTickets(now: Date = Date()) -> [FleetGPUDemandTicket] {
        let raw = snapshot?.waitingDemand ?? []
        return raw
            .filter { ticket in
                guard let rem = ticket.liveRemainingSeconds(now: now) else { return true }
                return rem > 0
            }
            .sorted { lhs, rhs in
                if lhs.priority != rhs.priority { return lhs.priority > rhs.priority }
                return lhs.ticketId < rhs.ticketId
            }
    }

    public func activeBalanceZone(now: Date = Date()) -> FleetGPUBalanceZoneSnapshot? {
        let tickets = activeWaitingDemandTickets(now: now)
        if let bz = snapshot?.balanceZone, bz.active || !bz.directives.isEmpty || !tickets.isEmpty {
            return bz
        }
        guard !tickets.isEmpty else { return nil }
        let waitingCaps = Array(Set(tickets.map(\.capability).filter { !$0.isEmpty })).sorted()
        let waitingSvcs = Array(Set(tickets.map(\.serviceId).filter { !$0.isEmpty })).sorted()
        return FleetGPUBalanceZoneSnapshot(
            active: true,
            reservedLanes: max(1, waitingSvcs.count),
            waitingServices: waitingSvcs,
            waitingCapabilities: waitingCaps
        )
    }

    public var orderedYieldDirectives: [FleetGPUYieldDirective] {
        guard let map = snapshot?.balanceZone?.directives, !map.isEmpty else { return [] }
        return map.values.sorted { lhs, rhs in
            if lhs.heldCards != rhs.heldCards { return lhs.heldCards > rhs.heldCards }
            return lhs.serviceId < rhs.serviceId
        }
    }

    public func yieldDirective(forNodeId nodeId: String) -> FleetGPUYieldDirective? {
        orderedYieldDirectives.first { $0.yieldNodes.contains(nodeId) }
    }

    public func nodeDisplayTitle(for nodeId: String) -> String {
        allNodes.first(where: { $0.nodeId == nodeId })?.displayName ?? nodeId
    }

    public func dynamicYieldBannerSummary(now: Date = Date()) -> (
        headline: String,
        detail: String,
        modeBadge: String,
        reservedLanes: Int,
        yieldNodeTitles: [String],
        tickets: [FleetGPUDemandTicket]
    )? {
        let tickets = activeWaitingDemandTickets(now: now)
        guard let bz = activeBalanceZone(now: now) else { return nil }
        let directives = orderedYieldDirectives
        guard bz.active || !directives.isEmpty || !tickets.isEmpty else { return nil }

        let targetTargets: [String] = {
            if let firstDir = directives.first, !firstDir.waitingCapabilities.isEmpty {
                return firstDir.waitingCapabilities
            }
            if !bz.waitingCapabilities.isEmpty { return bz.waitingCapabilities }
            let ticketCaps = tickets.map(\.capability).filter { !$0.isEmpty }
            if !ticketCaps.isEmpty { return Array(Set(ticketCaps)).sorted() }
            if !bz.waitingServices.isEmpty { return bz.waitingServices }
            return tickets.map(\.serviceId).filter { !$0.isEmpty }
        }()
        let targetLabel = targetTargets.isEmpty ? "跨服务交互请求" : targetTargets.joined(separator: " / ")

        if let primaryDir = directives.first {
            let yieldTitles = primaryDir.yieldNodes.map { nodeDisplayTitle(for: $0) }
            let headline: String
            let detail: String
            if primaryDir.yieldMode == "single_card_turn_yield" || primaryDir.targetMaxCards == 0 {
                headline = "动态避让中 · \(primaryDir.serviceId) 将在当前分片结束后礼让 1 回合予 \(targetLabel)"
                let nodeClause = yieldTitles.isEmpty ? "" : "退让节点：\(yieldTitles.joined(separator: "、")) · "
                detail = "\(nodeClause)单卡零强杀保护：待当前在算原子切片完成后自动释放并 --unload-self 归零显存。"
            } else {
                headline = "动态避让中 · \(primaryDir.serviceId) 正在从 \(primaryDir.heldCards) 卡缩容至 \(primaryDir.targetMaxCards) 卡礼让 \(targetLabel)"
                let nodeClause = yieldTitles.isEmpty ? "" : "退让节点：\(yieldTitles.joined(separator: "、")) · "
                detail = "\(nodeClause)保留 \(primaryDir.targetMaxCards) 卡继续稳跑不中断，腾出卡待当片完成即 --unload-self 归零显存。"
            }
            return (
                headline: headline,
                detail: detail,
                modeBadge: primaryDir.modeBadgeLabel,
                reservedLanes: max(1, bz.reservedLanes),
                yieldNodeTitles: yieldTitles,
                tickets: tickets
            )
        }

        let yieldTitles = bz.yieldNodes.map { nodeDisplayTitle(for: $0) }
        let lanes = max(1, bz.reservedLanes)
        return (
            headline: "动态平衡区已激活 · 已预留 \(lanes) 条算力通道礼让 \(targetLabel)",
            detail: "后台低优批次自动避让预留通道，并发广播 WoL 唤醒待命卡与轮询在途切片释放。",
            modeBadge: "平衡区预留 \(lanes) 通道",
            reservedLanes: lanes,
            yieldNodeTitles: yieldTitles,
            tickets: tickets
        )
    }

    /// Core glanceable cards for the Tailscale-style `.fleet` menu bar Popover (Tier 1 CUDA + Tier 0 Local Controller).
    public var popoverCoreNodes: [FleetGPUNodeSnapshot] {
        let candidates = allNodes.filter { $0.tier == .tier1LanCuda || $0.tier == .tier0Local }
        return candidates.sorted { lhs, rhs in
            if lhs.tier != rhs.tier {
                return lhs.tier == .tier1LanCuda
            }
            if lhs.priority != rhs.priority {
                return lhs.priority > rhs.priority
            }
            return lhs.nodeId < rhs.nodeId
        }
    }

    public func nodes(in tier: FleetComputeTier) -> [FleetGPUNodeSnapshot] {
        let q = searchQuery.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
        return allNodes
            .filter { $0.tier == tier }
            .filter { node in
                guard !q.isEmpty else { return true }
                let text = [
                    node.nodeId,
                    node.logicalNodeId,
                    node.displayName,
                    node.gpuName ?? "",
                    node.powerState.label,
                    node.primaryHolderSummary,
                ].joined(separator: " ").lowercased()
                return text.contains(q)
            }
            .sorted { lhs, rhs in
                if lhs.priority != rhs.priority { return lhs.priority > rhs.priority }
                return lhs.displayName.localizedStandardCompare(rhs.displayName) == .orderedAscending
            }
    }

    public var selectedNode: FleetGPUNodeSnapshot? {
        if let id = selectedNodeId, let found = allNodes.first(where: { $0.nodeId == id }) {
            return found
        }
        return allNodes.first(where: { $0.tier == .tier1LanCuda }) ?? allNodes.first
    }

    public func sixState(for node: FleetGPUNodeSnapshot, now: Date = Date()) -> FleetConsoleSixState {
        if let actionTitle = activeOperationTitle(forNode: node.nodeId) {
            return .asyncInProgress(operationTitle: actionTitle)
        }
        if let err = recoverableError {
            return .recoverableError(reason: err.reason, suggestion: err.suggestion)
        }
        if let snap = snapshot, snap.isStale(now: now, maxAgeSeconds: 90), node.tier == .tier1LanCuda {
            return .unconfiguredOrStale(lastObservedAt: snap.observedAt)
        }
        switch node.powerState {
        case .online:
            return .online(summary: node.primaryHolderSummary(now: now))
        case .sleeping:
            return .sleeping(expectedWakeSeconds: "35–45 秒")
        case .offline:
            return .offline(reason: "局域网 TCP 1.2s 预检未响应且未启用 WoL 唤醒，请检查主机电源、WSL2 端口转发或子网连通性。")
        case .unconfigured:
            if node.tier == .tier2HpcSlurm || node.tier == .tier3CloudColab {
                return .online(summary: node.tierNote ?? node.tier.boundaryDescription)
            }
            return .unconfiguredOrStale(lastObservedAt: snapshot?.observedAt)
        }
    }

    public var capabilityMatrixItems: [FleetCapabilityMatrixItem] {
        let q = searchQuery.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
        let cudaAndLocalNodes = allNodes.filter { $0.tier == .tier1LanCuda || $0.tier == .tier0Local }
        var effectiveCaps = capabilitiesMap
        if effectiveCaps.isEmpty {
            effectiveCaps = Self.defaultCapabilitySpecs()
        } else if effectiveCaps["immich-ml"] == nil {
            effectiveCaps["immich-ml"] = FleetCapabilitySpec(
                serviceId: "immich-ml",
                minVramGB: 4,
                allowedTiers: ["lan"],
                defaultModelRef: "immich-clip-buffalo_l",
                paramsProfile: "ttl_120s_arena_off",
                allowCloudFallback: false
            )
        }

        let orderedIds = Self.orderedCapabilityIds(from: effectiveCaps)
        return orderedIds.compactMap { capId -> FleetCapabilityMatrixItem? in
            guard let spec = effectiveCaps[capId] else { return nil }
            let cells: [FleetCapabilityDeploymentCell] = cudaAndLocalNodes.compactMap { node in
                let tierCode = node.tier == .tier0Local ? "local" : "lan"
                guard spec.allowedTiers.contains(tierCode) else { return nil }
                let svc = node.services.first(where: { $0.serviceId == spec.serviceId })
                    ?? FleetGPUServiceSnapshot(
                        serviceId: spec.serviceId,
                        port: Self.defaultPort(for: spec.serviceId),
                        kind: spec.serviceId,
                        endpoint: node.host.isEmpty ? "—" : "\(node.host):\(Self.defaultPort(for: spec.serviceId))",
                        online: false,
                        state: .unloaded,
                        vramTypicalGB: spec.minVramGB,
                        evictionPolicy: spec.serviceId == "immich-ml" ? "observe_and_avoid" : "cooperative_http"
                    )
                let matchingLease = node.activeLeases.first {
                    ($0.capability == capId || $0.serviceId == spec.serviceId) && !$0.isExpiredOrOrphan()
                }
                let elig = svc.politeEvictEligibility(activeLeases: node.activeLeases, nodePower: node.powerState)
                return FleetCapabilityDeploymentCell(
                    nodeId: node.nodeId,
                    nodeDisplayName: node.displayName,
                    powerState: node.powerState,
                    service: svc,
                    activeLease: matchingLease,
                    canPoliteEvict: elig.canEvict,
                    evictTooltip: elig.reasonTooltip
                )
            }
            let item = FleetCapabilityMatrixItem(capabilityId: capId, spec: spec, deployments: cells)
            if !q.isEmpty {
                let hay = [capId, item.title, spec.serviceId, spec.defaultModelRef ?? "", spec.paramsProfile ?? ""]
                    .joined(separator: " ")
                    .lowercased()
                if !hay.contains(q) { return nil }
            }
            return item
        }
    }

    public var selectedCapability: FleetCapabilityMatrixItem? {
        let items = capabilityMatrixItems
        if let id = selectedCapabilityId, let found = items.first(where: { $0.capabilityId == id }) {
            return found
        }
        return items.first
    }

    public var filteredModelRows: [FleetModelAlignmentRow] {
        let q = searchQuery.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
        guard !q.isEmpty else { return modelRows }
        return modelRows.filter { row in
            let hay = ([row.modelRef, row.lockedVersion, row.serviceId, row.runtimeSummary] + row.capabilities)
                .joined(separator: " ")
                .lowercased()
            return hay.contains(q)
        }
    }

    public var totalPrunableDeprecatedFiles: [String] {
        var seen = Set<String>()
        var result: [String] = []
        for row in modelRows {
            for ns in row.nodeStates {
                for file in ns.deprecatedFiles {
                    let key = "\(ns.nodeDisplayName): \(file)"
                    if seen.insert(key).inserted {
                        result.append(key)
                    }
                }
            }
        }
        return result
    }

    public var allActiveLeases: [FleetGPUActiveLease] {
        allNodes.flatMap { node in
            node.activeLeases.map { lease in
                var copy = lease
                if copy.nodeId == nil { copy.nodeId = node.nodeId }
                if copy.nodeDisplayName == nil { copy.nodeDisplayName = node.displayName }
                return copy
            }
        }
        .sorted { lhs, rhs in
            if lhs.isExpiredOrOrphan() != rhs.isExpiredOrOrphan() {
                return !lhs.isExpiredOrOrphan()
            }
            if lhs.priority != rhs.priority {
                return lhs.priority > rhs.priority
            }
            return lhs.leaseId < rhs.leaseId
        }
    }

    public var filteredRuns: [FleetCoreRunRecord] {
        recentRuns.filter { rec in
            switch activityFilter {
            case .all:
                break
            case .gpuOnly:
                if !rec.isGPURelated { return false }
            case .activeOnly:
                let s = rec.status.lowercased()
                if s != "started" && s != "running" { return false }
            case .attentionOnly:
                let bad = rec.timedOut
                    || rec.status.lowercased() == "failed"
                    || rec.status.lowercased() == "busy"
                    || ((rec.exitCode ?? 0) != 0)
                if !bad { return false }
            }
            return rec.matchesSearch(searchQuery)
        }
    }

    // MARK: - Keyboard Navigation Helpers

    public func switchTab(_ tab: FleetGPUConsoleTab) {
        selectedTab = tab
    }

    public func focusSearchField() {
        searchFocusToken &+= 1
    }

    public func clearRecoverableError() {
        recoverableError = nil
    }

    public func clearStatusBanner() {
        statusBannerMessage = nil
    }

    private func activeOperationTitle(forNode nodeId: String) -> String? {
        if inFlightActions.contains("wake:\(nodeId)") { return "发送局域网 WoL 唤醒包…" }
        if inFlightActions.contains("evict:\(nodeId)") { return "礼貌卸载空闲常驻显存…" }
        if inFlightActions.contains("probe:\(nodeId)") { return "直连探测节点实时显存…" }
        return nil
    }

    public var isRefreshingAny: Bool {
        inFlightActions.contains("refresh:fresh") || inFlightActions.contains("models:check")
    }

    // MARK: - Non-Blocking Async Actions (Zero MainActor Wait)

    public func reloadFastSnapshot(forceDecode: Bool) async {
        guard !isStaticFixtureMode else { return }
        let requestGen = nextSnapshotRequestGeneration()
        let env = ProcessInfo.processInfo.environment
        let explicitSnapshotPath = env["OPL_FLEET_GPU_SNAPSHOT_PATH"]?
            .trimmingCharacters(in: .whitespacesAndNewlines) ?? ""
        let gatewayDisabled = env["OPL_FLEET_GATEWAY_DISABLE"]?
            .trimmingCharacters(in: .whitespacesAndNewlines) == "1"
        let hostCopy = latestHostPayload

        if explicitSnapshotPath.isEmpty && !gatewayDisabled {
            if let decoded = await Self.fetchGatewayStatus() {
                if !decoded.nodes.isEmpty {
                    let shouldReloadCaps = capabilitiesMap.isEmpty || forceDecode
                    let caps = shouldReloadCaps
                        ? await Task.detached(priority: .utility) { Self.readCapabilitiesFromDisk() }.value
                        : [:]
                    guard requestGen >= appliedSnapshotGeneration else { return }
                    applySnapshotIfCurrent(
                        generation: requestGen,
                        document: decoded,
                        capabilities: caps,
                        hostPayload: hostCopy
                    )
                    return
                }
            }
        }

        guard requestGen >= appliedSnapshotGeneration else { return }
        let snapURL = Self.resolveGPUSnapshotURL()
        let prevMtime = lastSnapshotMtime

        let outcome = await Task.detached(priority: .userInitiated) { () -> (Date?, FleetGPUSnapshotDocument?, [String: FleetCapabilitySpec])? in
            let fm = FileManager.default
            guard fm.fileExists(atPath: snapURL.path) else { return nil }
            let mtime = (try? fm.attributesOfItem(atPath: snapURL.path))?[.modificationDate] as? Date
            if !forceDecode, let mtime, let prevMtime, mtime == prevMtime {
                return (mtime, nil, [:])
            }
            guard let data = try? Data(contentsOf: snapURL),
                  let decoded = try? JSONDecoder().decode(FleetGPUSnapshotDocument.self, from: data)
            else {
                return nil
            }
            let caps = Self.readCapabilitiesFromDisk()
            return (mtime, decoded, caps)
        }.value

        guard requestGen >= appliedSnapshotGeneration else { return }
        if let (mtime, decodedOpt, caps) = outcome {
            lastSnapshotMtime = mtime
            if let decoded = decodedOpt {
                applySnapshotIfCurrent(
                    generation: requestGen,
                    document: decoded,
                    capabilities: caps,
                    hostPayload: hostCopy
                )
            }
        } else if snapshot == nil {
            await forceFreshRefresh()
        }
    }

    public func forceFreshRefresh() async {
        guard !isStaticFixtureMode else {
            statusBannerMessage = "已完成全舰队实时显存与服务探活"
            return
        }
        let key = "refresh:fresh"
        guard !inFlightActions.contains(key) else { return }
        inFlightActions.insert(key)
        recoverableError = nil
        defer { inFlightActions.remove(key) }

        let requestGen = nextSnapshotRequestGeneration()
        let hostCopy = latestHostPayload
        let t0 = Date()
        let result = await Self.runFleetCoreAsync(["gpu", "status", "--fresh"], timeout: 10.0)
        let elapsedMs = Int(Date().timeIntervalSince(t0) * 1000)

        if let out = result.stdoutData,
           let decoded = try? JSONDecoder().decode(FleetGPUSnapshotDocument.self, from: out)
        {
            let caps = await Task.detached(priority: .utility) { Self.readCapabilitiesFromDisk() }.value
            if applySnapshotIfCurrent(
                generation: requestGen,
                document: decoded,
                capabilities: caps,
                hostPayload: hostCopy
            ) {
                appendLog(
                    title: "强制穿透缓存探活完成",
                    command: "opl-fleet-core gpu status --fresh",
                    durationMs: elapsedMs,
                    succeeded: true,
                    detail: "成功刷新 \(decoded.nodes.count) 台 CUDA 节点实时显存与服务驻留快照。"
                )
            }
            await refreshModelsAndRuns(checkUpstream: false)
        } else {
            recoverableError = (
                reason: "实时 GPU 探活未能完成（\(result.humanErrorSummary)）",
                suggestion: "请确认 ~/.local/bin/opl-fleet-core 已安装且当前机器已配置 Fleet 注册表，随后点击「重试」或按 ⌘R。"
            )
            appendLog(
                title: "实时 GPU 探活失败",
                command: "opl-fleet-core gpu status --fresh",
                durationMs: elapsedMs,
                succeeded: false,
                detail: result.humanErrorSummary
            )
        }
    }

    public func evictIdleVRAM(nodeId: String, serviceTitle: String? = nil) async {
        if let node = allNodes.first(where: { $0.nodeId == nodeId }),
           node.evictableWarmServices.isEmpty,
           node.hasBusyInference
        {
            recoverableError = (
                reason: "已拦截卸载请求：目标节点存在正在执行的推理或活跃租约",
                suggestion: "遵循工程红线 2（禁止打断忙中推理），请等待当前任务完成或归还过期租约后再释放空闲显存。"
            )
            return
        }
        guard !isStaticFixtureMode else {
            statusBannerMessage = "已礼貌释放 \(nodeId) 上的空闲热驻留显存"
            return
        }
        let key = "evict:\(nodeId)"
        guard !inFlightActions.contains(key) else { return }
        inFlightActions.insert(key)
        recoverableError = nil
        defer { inFlightActions.remove(key) }

        let t0 = Date()
        let result = await Self.runFleetCoreAsync(["gpu", "evict", "--node", nodeId, "--force-idle-only"], timeout: 12.0)
        let elapsedMs = Int(Date().timeIntervalSince(t0) * 1000)

        if result.exitCode == 0 {
            statusBannerMessage = "已安全回收 \(serviceTitle ?? nodeId) 的空闲显存（忙中服务未受影响）"
            appendLog(
                title: "礼貌卸载空闲显存完成",
                command: "opl-fleet-core gpu evict --node \(nodeId) --force-idle-only",
                durationMs: elapsedMs,
                succeeded: true,
                detail: result.compactStdoutPreview
            )
            await reloadFastSnapshot(forceDecode: true)
        } else {
            recoverableError = (
                reason: "释放空闲显存未成功（\(result.humanErrorSummary)）",
                suggestion: "对端服务可能刚进入推理繁忙态（409 保护）或网络短暂抖动，请按 ⌘R 刷新确认最新状态。"
            )
            appendLog(
                title: "礼貌卸载空闲显存失败",
                command: "opl-fleet-core gpu evict --node \(nodeId) --force-idle-only",
                durationMs: elapsedMs,
                succeeded: false,
                detail: result.humanErrorSummary
            )
        }
    }

    public func wakeNode(nodeId: String) async {
        guard !isStaticFixtureMode else {
            statusBannerMessage = "已发送 WoL 魔术包，预计 35–45 秒恢复在线"
            return
        }
        let key = "wake:\(nodeId)"
        guard !inFlightActions.contains(key) else { return }
        inFlightActions.insert(key)
        recoverableError = nil
        defer { inFlightActions.remove(key) }

        let t0 = Date()
        let result = await Self.runFleetPythonAsync(["power", "wake", nodeId, "--wait", "0"], timeout: 10.0)
        let elapsedMs = Int(Date().timeIntervalSince(t0) * 1000)

        if result.exitCode == 0 {
            statusBannerMessage = "已向 \(nodeId) 发送局域网 WoL 唤醒包（预计 35–45 秒恢复 CUDA 端口）"
            appendLog(
                title: "发送 WoL 远程唤醒指令",
                command: "opl-fleet power wake \(nodeId) --wait 0",
                durationMs: elapsedMs,
                succeeded: true,
                detail: "魔术包已发出，将在后台非阻塞轮询节点上线状态。"
            )
            Task { @MainActor [weak self] in
                for delaySec in [6, 16, 32, 44] {
                    try? await Task.sleep(for: .seconds(delaySec))
                    guard let self, self.isConsoleWindowVisible || self.isPopoverFleetVisible else { return }
                    await self.forceFreshRefresh()
                }
            }
        } else {
            recoverableError = (
                reason: "发送远程唤醒指令失败（\(result.humanErrorSummary)）",
                suggestion: "请检查该节点 routes.json 中是否已配置 power_control MAC 地址与局域网广播路由。"
            )
            appendLog(
                title: "WoL 远程唤醒失败",
                command: "opl-fleet power wake \(nodeId) --wait 0",
                durationMs: elapsedMs,
                succeeded: false,
                detail: result.humanErrorSummary
            )
        }
    }

    public func probeSingleNode(nodeId: String) async {
        guard !isStaticFixtureMode else {
            statusBannerMessage = "节点 \(nodeId) 服务探活响应正常"
            return
        }
        let key = "probe:\(nodeId)"
        guard !inFlightActions.contains(key) else { return }
        inFlightActions.insert(key)
        defer { inFlightActions.remove(key) }

        let t0 = Date()
        let result = await Self.runFleetCoreAsync(["gpu", "status", "--fresh", "--node", nodeId], timeout: 8.0)
        let elapsedMs = Int(Date().timeIntervalSince(t0) * 1000)
        if result.exitCode == 0 {
            statusBannerMessage = "节点 \(nodeId) 实时探活完成（耗时 \(elapsedMs) ms）"
            appendLog(
                title: "单节点服务实时探活",
                command: "opl-fleet-core gpu status --fresh --node \(nodeId)",
                durationMs: elapsedMs,
                succeeded: true,
                detail: "探活耗时 \(elapsedMs) ms。"
            )
            await reloadFastSnapshot(forceDecode: true)
        } else {
            recoverableError = (
                reason: "节点 \(nodeId) 探活失败（\(result.humanErrorSummary)）",
                suggestion: "请检查目标主机是否处于 S4 休眠或端口转发尚未就绪。"
            )
        }
    }

    public func refreshModelsAndRuns(checkUpstream: Bool) async {
        guard !isStaticFixtureMode else { return }
        let key = checkUpstream ? "models:upstream" : "models:check"
        guard !inFlightActions.contains(key) else { return }
        inFlightActions.insert(key)
        defer { inFlightActions.remove(key) }

        lastModelsReloadAt = Date()
        let nodeNames = Dictionary(uniqueKeysWithValues: allNodes.map { ($0.nodeId, $0.displayName) })

        async let syncRes = Self.runFleetPythonAsync(["model", "sync", "--check"], timeout: 15.0)
        async let healthRes = Self.runFleetPythonAsync(["workload", "health"], timeout: 12.0)
        async let runsRes = Self.runFleetCoreAsync(["runs", "--limit", "40"], timeout: 8.0)
        async let upstreamRes: CLIExecResult? = checkUpstream
            ? await Self.runFleetPythonAsync(["model", "check-updates"], timeout: 20.0)
            : nil

        let (syncOut, healthOut, runsOut, upOut) = await (syncRes, healthRes, runsRes, upstreamRes)

        if let runsData = runsOut.stdoutData,
           let env = try? JSONDecoder().decode(FleetCoreRunsEnvelope.self, from: runsData)
        {
            self.recentRuns = env.runs
        }

        let parsedHealth = Self.parseRuntimeBaseline(from: healthOut.stdoutData, currentSnapshot: snapshot)
        self.runtimeBaseline = parsedHealth

        let parsedModels = Self.parseModelAlignmentRows(
            syncCheckData: syncOut.stdoutData,
            upstreamData: upOut?.stdoutData,
            nodeDisplayNames: nodeNames,
            runtimeBaseline: parsedHealth
        )
        if !parsedModels.isEmpty {
            self.modelRows = parsedModels
            if selectedModelRef == nil {
                selectedModelRef = parsedModels.first?.modelRef
            }
        }

        if checkUpstream, let upOut {
            isLogDrawerExpanded = true
            if upOut.exitCode == 0 {
                statusBannerMessage = "上游模型版本只读巡检完成（仅供人工审阅，绝不自动热升级权重）"
                appendLog(
                    title: "上游模型版本雷达只读探测完成",
                    command: "opl-fleet model check-updates",
                    durationMs: upOut.durationMs,
                    succeeded: true,
                    detail: upOut.compactStdoutPreview
                )
            } else {
                recoverableError = (
                    reason: "检查上游模型更新未完成（\(upOut.humanErrorSummary)）",
                    suggestion: "网络或上游仓库 API 可能暂时限流，本地锁定权重不受影响，可稍后重试。"
                )
            }
        }
    }

    public func syncMissingModels() async {
        guard !isStaticFixtureMode else {
            statusBannerMessage = "已触发局域网/NAS 优先缺失模型对齐同步"
            return
        }
        let key = "models:sync-apply"
        guard !inFlightActions.contains(key) else { return }
        inFlightActions.insert(key)
        recoverableError = nil
        isLogDrawerExpanded = true
        defer { inFlightActions.remove(key) }

        let result = await Self.runFleetPythonAsync(["model", "sync", "--apply"], timeout: Self.modelSyncApplyTimeoutSeconds)
        if result.exitCode == 0 {
            statusBannerMessage = "缺失模型权重已完成局域网/缓存对齐并校验 SHA-256"
            appendLog(
                title: "同步缺失节点模型权重完成",
                command: "opl-fleet model sync --apply",
                durationMs: result.durationMs,
                succeeded: true,
                detail: result.compactStdoutPreview
            )
            await refreshModelsAndRuns(checkUpstream: false)
        } else {
            recoverableError = (
                reason: "模型同步未完成（\(result.humanErrorSummary)）",
                suggestion: "若部分节点处于 S4 休眠，请先唤醒对应节点后再执行「同步缺失节点」。"
            )
            appendLog(
                title: "同步缺失节点模型权重失败",
                command: "opl-fleet model sync --apply",
                durationMs: result.durationMs,
                succeeded: false,
                detail: result.humanErrorSummary
            )
        }
    }

    public func confirmAndPruneDeprecatedWeights() async {
        pendingPruneConfirmation = false
        guard !isStaticFixtureMode else {
            statusBannerMessage = "已清理已淘汰的旧版模型权重"
            return
        }
        let key = "models:prune"
        guard !inFlightActions.contains(key) else { return }
        inFlightActions.insert(key)
        recoverableError = nil
        isLogDrawerExpanded = true
        defer { inFlightActions.remove(key) }

        let result = await Self.runFleetPythonAsync(["model", "sync", "--prune-deprecated"], timeout: 60.0)
        if result.exitCode == 0 {
            statusBannerMessage = "已安全清理所有在线节点上的废弃模型权重"
            appendLog(
                title: "清理废弃旧版模型权重完成",
                command: "opl-fleet model sync --prune-deprecated",
                durationMs: result.durationMs,
                succeeded: true,
                detail: result.compactStdoutPreview
            )
            await refreshModelsAndRuns(checkUpstream: false)
        } else {
            recoverableError = (
                reason: "清理废弃权重未完成（\(result.humanErrorSummary)）",
                suggestion: "请查看下方日志抽屉了解具体节点响应，确保目标节点无活跃文件占用后重试。"
            )
            appendLog(
                title: "清理废弃旧版模型权重失败",
                command: "opl-fleet model sync --prune-deprecated",
                durationMs: result.durationMs,
                succeeded: false,
                detail: result.humanErrorSummary
            )
        }
    }

    public func confirmAndReleaseLease(_ lease: FleetGPUActiveLease) async {
        pendingLeaseReleaseTarget = nil
        guard let nodeId = lease.nodeId, !nodeId.isEmpty else { return }
        guard !isStaticFixtureMode else {
            statusBannerMessage = "已归还节点 \(nodeId) 上的租约 \(lease.ownerTask)"
            return
        }
        let key = "lease:release:\(lease.leaseId)"
        guard !inFlightActions.contains(key) else { return }
        inFlightActions.insert(key)
        recoverableError = nil
        defer { inFlightActions.remove(key) }

        let gatewayDisabled = ProcessInfo.processInfo.environment["OPL_FLEET_GATEWAY_DISABLE"]?
            .trimmingCharacters(in: .whitespacesAndNewlines) == "1"
        if let nonce = lease.nonce, !nonce.isEmpty, !gatewayDisabled {
            let gwURL = Self.resolveFleetGatewayURL()
            let gwResult = await Self.releaseLeaseViaGateway(nodeId: nodeId, lease: lease, gatewayURL: gwURL)
            if gwResult.handled {
                let gwCmd = "POST \(gwURL.absoluteString)/v1/leases/release"
                if gwResult.succeeded {
                    statusBannerMessage = "已安全归还租约 \(lease.ownerTask)"
                    appendLog(
                        title: "手动归还租约成功",
                        command: gwCmd,
                        durationMs: gwResult.durationMs,
                        succeeded: true,
                        detail: gwResult.detail
                    )
                    await reloadFastSnapshot(forceDecode: true)
                } else {
                    recoverableError = (
                        reason: "手动归还租约未通过 CAS 校验（\(gwResult.detail)）",
                        suggestion: "活跃租约需持有原始 nonce 才允许归还；若为过期孤儿租约，下次申请或过期回收将自动清理。"
                    )
                    appendLog(
                        title: "手动归还租约被拒绝",
                        command: gwCmd,
                        durationMs: gwResult.durationMs,
                        succeeded: false,
                        detail: gwResult.detail
                    )
                }
                return
            }
        }

        let args: [String]
        let cmdLabel: String
        if let nonce = lease.nonce, !nonce.isEmpty {
            args = [
                "cap", "release",
                "--node", nodeId,
                "--lease-id", lease.leaseId,
                "--generation", "\(lease.generation)",
                "--nonce", nonce,
                "--owner-task", lease.ownerTask,
            ]
            cmdLabel = "opl-fleet-core cap release --node \(nodeId) --lease-id \(lease.leaseId)"
        } else {
            args = ["lease", "release", nodeId, "--lease-id", lease.leaseId]
            cmdLabel = "opl-fleet-core lease release \(nodeId) --lease-id \(lease.leaseId)"
        }

        let result = await Self.runFleetCoreAsync(args, timeout: 8.0)
        if result.exitCode == 0 {
            statusBannerMessage = "已安全归还租约 \(lease.ownerTask)"
            appendLog(
                title: "手动归还租约成功",
                command: cmdLabel,
                durationMs: result.durationMs,
                succeeded: true,
                detail: result.compactStdoutPreview
            )
            await forceFreshRefresh()
        } else {
            // Fallback via Python `opl-fleet lease reap` for expired orphan cleanup
            let reap = await Self.runFleetPythonAsync(["lease", "show"], timeout: 8.0)
            if reap.exitCode == 0 {
                await forceFreshRefresh()
            }
            recoverableError = (
                reason: "手动归还租约未通过 CAS 校验（\(result.humanErrorSummary)）",
                suggestion: "活跃租约需持有原始 nonce 才允许归还；若为过期孤儿租约，下次申请或过期回收将自动清理。"
            )
            appendLog(
                title: "手动归还租约被拒绝",
                command: cmdLabel,
                durationMs: result.durationMs,
                succeeded: false,
                detail: result.humanErrorSummary
            )
        }
    }

    public func copySSHTarget(for node: FleetGPUNodeSnapshot) {
        let target = node.sshTarget ?? (node.host.isEmpty ? node.nodeId : "ssh \(node.host)")
        let command = target.hasPrefix("ssh ") ? target : "ssh \(target)"
        NSPasteboard.general.clearContents()
        NSPasteboard.general.setString(command, forType: .string)
        statusBannerMessage = "已复制 SSH 连接命令：\(command)"
    }

    public func openTerminalForNode(_ node: FleetGPUNodeSnapshot) {
        copySSHTarget(for: node)
        if let terminalURL = NSWorkspace.shared.urlForApplication(withBundleIdentifier: "com.apple.Terminal") {
            let config = NSWorkspace.OpenConfiguration()
            config.activates = true
            NSWorkspace.shared.openApplication(at: terminalURL, configuration: config, completionHandler: nil)
        }
    }

    public func copyEndpoint(_ endpoint: String) {
        guard !endpoint.isEmpty, endpoint != "—" else { return }
        NSPasteboard.general.clearContents()
        NSPasteboard.general.setString(endpoint, forType: .string)
        statusBannerMessage = "已复制服务端点：\(endpoint)"
    }

    private func ensureValidSelections() {
        let nodes = allNodes
        if selectedNodeId == nil || !nodes.contains(where: { $0.nodeId == selectedNodeId }) {
            selectedNodeId = nodes.first(where: { $0.tier == .tier1LanCuda })?.nodeId ?? nodes.first?.nodeId
        }
        let caps = capabilityMatrixItems
        if selectedCapabilityId == nil || !caps.contains(where: { $0.capabilityId == selectedCapabilityId }) {
            selectedCapabilityId = caps.first?.capabilityId
        }
        if selectedModelRef == nil || !modelRows.contains(where: { $0.modelRef == selectedModelRef }) {
            selectedModelRef = modelRows.first?.modelRef
        }
    }

    private func appendLog(title: String, command: String, durationMs: Int, succeeded: Bool, detail: String) {
        let entry = FleetConsoleLogEntry(
            title: title,
            commandLabel: command,
            durationMs: durationMs,
            succeeded: succeeded,
            detail: detail
        )
        logs.insert(entry, at: 0)
        if logs.count > 40 {
            logs.removeLast(logs.count - 40)
        }
    }

    // MARK: - Dynamic Runtime Discovery & Subprocess Helpers (Off MainActor)

    private struct CLIExecResult: Sendable {
        let exitCode: Int32
        let stdout: String
        let stderr: String
        let durationMs: Int

        var stdoutData: Data? {
            let trimmed = stdout.trimmingCharacters(in: .whitespacesAndNewlines)
            guard !trimmed.isEmpty else { return nil }
            return trimmed.data(using: .utf8)
        }

        var compactStdoutPreview: String {
            let clean = stdout
                .components(separatedBy: .whitespacesAndNewlines)
                .filter { !$0.isEmpty }
                .joined(separator: " ")
            if clean.isEmpty { return "执行成功（0 输出）" }
            return clean.count > 220 ? String(clean.prefix(219)) + "…" : clean
        }

        var humanErrorSummary: String {
            for candidate in [stderr, stdout] {
                if let data = candidate.data(using: .utf8),
                   let obj = try? JSONSerialization.jsonObject(with: data) as? [String: Any]
                {
                    if let msg = obj["message"] as? String, !msg.isEmpty { return msg }
                    if let err = obj["error"] as? String, !err.isEmpty { return err }
                }
            }
            let raw = (stderr.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty ? stdout : stderr)
                .components(separatedBy: .whitespacesAndNewlines)
                .filter { !$0.isEmpty }
                .joined(separator: " ")
            if raw.isEmpty { return "退出码 \(exitCode)" }
            return raw.count > 140 ? String(raw.prefix(139)) + "…" : raw
        }
    }

    nonisolated internal static let defaultFleetGatewayURL = URL(string: "http://127.0.0.1:18945")!

    nonisolated internal static func resolveFleetGatewayURL(
        environment: [String: String] = ProcessInfo.processInfo.environment,
        homeDirectory: URL = FileManager.default.homeDirectoryForCurrentUser
    ) -> URL {
        if let raw = environment["OPL_FLEET_GATEWAY_URL"]?
            .trimmingCharacters(in: .whitespacesAndNewlines),
           !raw.isEmpty,
           case .success(let validated) = MatrixDeepLinkRouter.validateLoopbackOrigin(raw)
        {
            return validated
        }
        let nodeTomlURL = homeDirectory.appendingPathComponent(".config/opl/node.toml")
        if let content = try? String(contentsOf: nodeTomlURL, encoding: .utf8) {
            for line in content.components(separatedBy: .newlines) {
                let trimmed = line.trimmingCharacters(in: .whitespaces)
                guard !trimmed.hasPrefix("#"),
                      let eq = trimmed.firstIndex(of: "=")
                else { continue }
                let key = trimmed[..<eq].trimmingCharacters(in: .whitespaces)
                guard key == "fleet_gateway_url" else { continue }
                let rhs = trimmed[trimmed.index(after: eq)...]
                    .trimmingCharacters(in: .whitespaces)
                    .trimmingCharacters(in: CharacterSet(charactersIn: "\"'"))
                if !rhs.isEmpty,
                   case .success(let validated) = MatrixDeepLinkRouter.validateLoopbackOrigin(rhs)
                {
                    return validated
                }
            }
        }
        return defaultFleetGatewayURL
    }

    nonisolated private static func makeLoopbackSession(timeout: TimeInterval) -> URLSession {
        let config = URLSessionConfiguration.ephemeral
        config.connectionProxyDictionary = [:]
        config.timeoutIntervalForRequest = timeout
        config.timeoutIntervalForResource = timeout
        return URLSession(configuration: config)
    }

    nonisolated internal static func fetchGatewayStatus(
        gatewayURL: URL? = nil,
        timeout: TimeInterval = 1.5,
        session: URLSession? = nil
    ) async -> FleetGPUSnapshotDocument? {
        let candidate = gatewayURL ?? resolveFleetGatewayURL()
        guard case .success(let base) = MatrixDeepLinkRouter.validateLoopbackOrigin(candidate.absoluteString) else {
            return nil
        }
        let url = base.appendingPathComponent("v1/status")
        var req = URLRequest(url: url, timeoutInterval: timeout)
        req.httpMethod = "GET"
        req.setValue("application/json", forHTTPHeaderField: "Accept")
        let activeSession = session ?? makeLoopbackSession(timeout: timeout)
        defer {
            if session == nil {
                activeSession.finishTasksAndInvalidate()
            }
        }
        do {
            let (data, response) = try await activeSession.data(for: req)
            guard let http = response as? HTTPURLResponse, http.statusCode == 200 else {
                return nil
            }
            var decoded = try JSONDecoder().decode(FleetGPUSnapshotDocument.self, from: data)
            if decoded.snapshotSource == "cache" {
                decoded.snapshotSource = "gateway"
            }
            return decoded
        } catch {
            return nil
        }
    }

    nonisolated internal static func releaseLeaseViaGateway(
        nodeId: String,
        lease: FleetGPUActiveLease,
        gatewayURL: URL? = nil,
        timeout: TimeInterval = 5.0,
        session: URLSession? = nil
    ) async -> (handled: Bool, succeeded: Bool, statusCode: Int, durationMs: Int, detail: String) {
        let nonce = lease.nonce?.trimmingCharacters(in: .whitespacesAndNewlines) ?? ""
        guard !nonce.isEmpty else {
            return (false, false, 0, 0, "missing nonce")
        }
        let candidate = gatewayURL ?? resolveFleetGatewayURL()
        guard case .success(let base) = MatrixDeepLinkRouter.validateLoopbackOrigin(candidate.absoluteString) else {
            return (true, false, 0, 0, "已拦截非回环网关地址，拒绝发送 CAS nonce")
        }
        let url = base.appendingPathComponent("v1/leases/release")
        let bodyObj: [String: Any] = [
            "lease_id": lease.leaseId,
            "node_id": nodeId,
            "generation": lease.generation,
            "nonce": nonce,
            "owner_task": lease.ownerTask,
        ]
        guard let bodyData = try? JSONSerialization.data(withJSONObject: bodyObj) else {
            return (false, false, 0, 0, "failed to encode release payload")
        }
        var req = URLRequest(url: url, timeoutInterval: timeout)
        req.httpMethod = "POST"
        req.httpBody = bodyData
        req.setValue("application/json", forHTTPHeaderField: "Content-Type")
        req.setValue("application/json", forHTTPHeaderField: "Accept")
        let activeSession = session ?? makeLoopbackSession(timeout: timeout)
        defer {
            if session == nil {
                activeSession.finishTasksAndInvalidate()
            }
        }
        let t0 = Date()
        do {
            let (data, response) = try await activeSession.data(for: req)
            let ms = Int(Date().timeIntervalSince(t0) * 1000)
            guard let http = response as? HTTPURLResponse else {
                return (false, false, 0, ms, "non-HTTP response")
            }
            let code = http.statusCode
            let parsed = (try? JSONSerialization.jsonObject(with: data)) as? [String: Any]
            let rawText = String(data: data, encoding: .utf8)?
                .components(separatedBy: .whitespacesAndNewlines)
                .filter { !$0.isEmpty }
                .joined(separator: " ") ?? ""
            let preview = rawText.count > 220 ? String(rawText.prefix(219)) + "…" : rawText
            if code == 200 && (parsed?["ok"] as? Bool) == true {
                return (true, true, code, ms, preview.isEmpty ? "归还成功" : preview)
            }
            if code == 400 || code == 404 || code == 409 {
                let msg = (parsed?["message"] as? String)
                    ?? (parsed?["error"] as? String)
                    ?? (parsed?["error_code"] as? String)
                    ?? (preview.isEmpty ? "HTTP \(code)" : preview)
                return (true, false, code, ms, msg)
            }
            let fallbackMsg = (parsed?["message"] as? String) ?? (preview.isEmpty ? "HTTP \(code)" : preview)
            return (false, false, code, ms, fallbackMsg)
        } catch {
            let ms = Int(Date().timeIntervalSince(t0) * 1000)
            return (false, false, 0, ms, error.localizedDescription)
        }
    }

    nonisolated private static func resolveGPUSnapshotURL() -> URL {
        if let explicit = ProcessInfo.processInfo.environment["OPL_FLEET_GPU_SNAPSHOT_PATH"],
           !explicit.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
        {
            return URL(fileURLWithPath: (explicit as NSString).expandingTildeInPath)
        }
        return FileManager.default.homeDirectoryForCurrentUser
            .appendingPathComponent(".local/state/opl-fleet/gpu_status_snapshot.json")
    }

    nonisolated private static func discoverFleetRegistryDir() -> URL? {
        let fm = FileManager.default
        if let explicit = ProcessInfo.processInfo.environment["OPL_FLEET_REGISTRY_DIR"],
           !explicit.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
        {
            let url = URL(fileURLWithPath: (explicit as NSString).expandingTildeInPath)
            if fm.fileExists(atPath: url.appendingPathComponent("nodes.json").path) {
                return url
            }
        }
        let home = fm.homeDirectoryForCurrentUser
        let instanceCfg = home.appendingPathComponent(".config/opl-flow/instance.json")
        if let data = try? Data(contentsOf: instanceCfg),
           let obj = try? JSONSerialization.jsonObject(with: data) as? [String: Any],
           let rootPath = (obj["instance_root"] as? String) ?? (obj["path"] as? String)
        {
            let expanded = URL(fileURLWithPath: (rootPath as NSString).expandingTildeInPath)
            let fleetDir = expanded.appendingPathComponent("fleet")
            if fm.fileExists(atPath: fleetDir.appendingPathComponent("nodes.json").path) {
                return fleetDir
            }
        }
        let workspaceDir = home.appendingPathComponent("workspace")
        if let children = try? fm.contentsOfDirectory(at: workspaceDir, includingPropertiesForKeys: nil) {
            for child in children where child.lastPathComponent.hasPrefix("opl-instance-") {
                let fleetDir = child.appendingPathComponent("fleet")
                if fm.fileExists(atPath: fleetDir.appendingPathComponent("nodes.json").path) {
                    return fleetDir
                }
            }
        }
        return nil
    }

    nonisolated private static func readCapabilitiesFromDisk() -> [String: FleetCapabilitySpec] {
        var specs = defaultCapabilitySpecs()
        if let dir = discoverFleetRegistryDir() {
            let capURL = dir.appendingPathComponent("capabilities.json")
            if let data = try? Data(contentsOf: capURL),
               let doc = try? JSONDecoder().decode(FleetCapabilitiesDocument.self, from: data)
            {
                for (k, v) in doc.capabilities {
                    specs[k] = v
                }
            }
        }
        if specs["immich-ml"] == nil {
            specs["immich-ml"] = FleetCapabilitySpec(
                serviceId: "immich-ml",
                minVramGB: 4,
                allowedTiers: ["lan"],
                defaultModelRef: "immich-clip-buffalo_l",
                paramsProfile: "ttl_120s_arena_off",
                allowCloudFallback: false
            )
        }
        return specs
    }

    nonisolated private static func runFleetCoreAsync(_ args: [String], timeout: TimeInterval) async -> CLIExecResult {
        await Task.detached(priority: .userInitiated) {
            let home = FileManager.default.homeDirectoryForCurrentUser.path
            let candidates = [
                ProcessInfo.processInfo.environment["OPL_FLEET_CORE_BIN"],
                "\(home)/.local/bin/opl-fleet-core",
                "\(home)/workspace/opl-flow/native/opl-fleet-core/target/release/opl-fleet-core",
            ].compactMap { $0 }
            guard let bin = candidates.first(where: { FileManager.default.isExecutableFile(atPath: $0) }) else {
                return CLIExecResult(exitCode: 127, stdout: "", stderr: "未找到可执行文件 opl-fleet-core", durationMs: 0)
            }
            return executeCLI(executablePath: bin, arguments: args, timeout: timeout)
        }.value
    }

    nonisolated private static func runFleetPythonAsync(_ args: [String], timeout: TimeInterval) async -> CLIExecResult {
        await Task.detached(priority: .utility) {
            let home = FileManager.default.homeDirectoryForCurrentUser.path
            let candidates = [
                ProcessInfo.processInfo.environment["OPL_FLEET_BIN"],
                "\(home)/.local/bin/opl-fleet",
                "\(home)/workspace/opl-flow/scripts/opl_fleet.py",
            ].compactMap { $0 }
            guard let bin = candidates.first(where: { FileManager.default.isExecutableFile(atPath: $0) }) else {
                return CLIExecResult(exitCode: 127, stdout: "", stderr: "未找到可执行文件 opl-fleet", durationMs: 0)
            }
            return executeCLI(executablePath: bin, arguments: args, timeout: timeout)
        }.value
    }

    nonisolated private static func executeCLI(executablePath: String, arguments: [String], timeout: TimeInterval) -> CLIExecResult {
        let home = FileManager.default.homeDirectoryForCurrentUser.path
        var env = ProcessInfo.processInfo.environment
        env["PATH"] = "\(home)/.local/bin:/opt/homebrew/bin:/usr/local/bin:/usr/bin:/bin:\(env["PATH"] ?? "")"
        let t0 = Date()
        let out = EmbeddedLifecycle.captureProcessOutput(
            URL(fileURLWithPath: executablePath),
            arguments: arguments,
            environment: env,
            timeoutSeconds: timeout
        )
        let ms = Int(Date().timeIntervalSince(t0) * 1000)
        guard let out else {
            return CLIExecResult(exitCode: -1, stdout: "", stderr: "命令超时或无法启动进程", durationMs: ms)
        }
        return CLIExecResult(
            exitCode: out.terminationStatus,
            stdout: out.stdout,
            stderr: out.stderr,
            durationMs: ms
        )
    }

    public nonisolated static let modelSyncApplyTimeoutSeconds: TimeInterval = 1800.0

    nonisolated internal static func enrichSnapshotWithTiers(
        raw: FleetGPUSnapshotDocument,
        hostPayload: FleetHostSlotPayload?
    ) -> FleetGPUSnapshotDocument {
        var result = raw
        let localMemGB = max(16, Int(ProcessInfo.processInfo.physicalMemory / (1024 * 1024 * 1024)))
        let localCores = ProcessInfo.processInfo.activeProcessorCount
        var mergedNodes: [FleetGPUNodeSnapshot] = raw.nodes.map { node in
            var copy = node
            let match = hostPayload?.nodes.first(where: {
                $0.nodeId == node.nodeId || $0.nodeId == node.logicalNodeId || (node.tier == .tier0Local && $0.isLocal)
            })
            if let match {
                copy.cpuCores = copy.cpuCores ?? match.cpuCores
                copy.systemMemoryGB = copy.systemMemoryGB ?? match.memoryGb
                if (copy.gpuName ?? "").isEmpty, let gs = match.gpuSummary, !gs.isEmpty {
                    copy.gpuName = gs
                }
            }
            if copy.tier == .tier0Local {
                let effMemGB = copy.systemMemoryGB ?? localMemGB
                copy.cpuCores = copy.cpuCores ?? localCores
                copy.systemMemoryGB = effMemGB
                if (copy.gpuName ?? "").isEmpty {
                    copy.gpuName = "Apple Silicon Unified GPU (MPS / MLX)"
                }
                if copy.vramTotalMiB <= 0 {
                    copy.vramTotalMiB = effMemGB * 1024
                }
                if copy.vramFreeMiB <= 0 {
                    copy.vramFreeMiB = max(0, copy.vramTotalMiB - copy.vramUsedMiB)
                }
                if copy.chipSpecSummary == nil {
                    let c = copy.cpuCores ?? localCores
                    copy.chipSpecSummary = "\(c)-Core Apple Silicon · \(effMemGB) GB 统一内存"
                }
                if copy.tierNote == nil {
                    copy.tierNote = "本机常开控制面中枢与 MPS/MLX 零延迟交互兜底"
                }
            } else if let match, copy.chipSpecSummary == nil {
                var parts: [String] = []
                if let c = match.cpuCores { parts.append("\(c)-Core CPU") }
                if let m = match.memoryGb { parts.append("\(m) GB RAM") }
                if let g = copy.gpuName { parts.append(g) }
                if !parts.isEmpty { copy.chipSpecSummary = parts.joined(separator: " · ") }
            }
            return copy
        }

        // Synthesize additional Tier 0 Apple Silicon nodes from hostPayload (or local machine fallback when older snapshots omit tier=local)
        if let hostNodes = hostPayload?.nodes {
            for hn in hostNodes where hn.isLocal || hn.labels.contains("apple-silicon") || hn.labels.contains("macos") {
                guard !mergedNodes.contains(where: {
                    $0.nodeId == hn.nodeId || $0.logicalNodeId == hn.nodeId || ($0.tier == .tier0Local && hn.isLocal)
                }) else { continue }
                let memGB = hn.memoryGb ?? Int(ProcessInfo.processInfo.physicalMemory / (1024 * 1024 * 1024))
                let totalMiB = max(16, memGB) * 1024
                let power: FleetGPUPowerState = hn.liveState.isOnline ? .online : (hn.wakeCapable ? .sleeping : .offline)
                mergedNodes.append(
                    FleetGPUNodeSnapshot(
                        nodeId: hn.nodeId,
                        logicalNodeId: hn.nodeId,
                        displayName: hn.displayName,
                        tier: .tier0Local,
                        gpuApi: "metal",
                        gpuName: hn.gpuSummary ?? "Apple Silicon Unified GPU (MPS / MLX)",
                        chipSpecSummary: [
                            hn.cpuCores.map { "\($0)-Core Apple Silicon" },
                            "\(memGB) GB 统一内存",
                        ].compactMap { $0 }.joined(separator: " · "),
                        priority: hn.priority,
                        host: hn.isLocal ? "127.0.0.1" : hn.nodeId,
                        wakeable: hn.wakeCapable,
                        powerState: power,
                        vramUsedMiB: 0,
                        vramTotalMiB: totalMiB,
                        vramFreeMiB: totalMiB,
                        cpuCores: hn.cpuCores,
                        systemMemoryGB: memGB,
                        tierNote: hn.isLocal ? "本机常开控制面中枢与 MPS/MLX 零延迟交互兜底" : "按需便携 Apple Silicon 统一内存节点"
                    )
                )
            }
        } else if !mergedNodes.contains(where: { $0.tier == .tier0Local }) {
            let memGB = max(16, Int(ProcessInfo.processInfo.physicalMemory / (1024 * 1024 * 1024)))
            let totalMiB = memGB * 1024
            mergedNodes.insert(
                FleetGPUNodeSnapshot(
                    nodeId: raw.controller,
                    logicalNodeId: raw.controller,
                    displayName: Host.current().localizedName ?? "本机 Apple Silicon 中枢",
                    tier: .tier0Local,
                    gpuApi: "metal",
                    gpuName: "Apple Silicon Unified GPU (MPS / MLX)",
                    chipSpecSummary: "\(ProcessInfo.processInfo.activeProcessorCount)-Core CPU · \(memGB) GB 统一内存",
                    priority: 950,
                    host: "127.0.0.1",
                    wakeable: false,
                    powerState: .online,
                    vramUsedMiB: 0,
                    vramTotalMiB: totalMiB,
                    vramFreeMiB: totalMiB,
                    cpuCores: ProcessInfo.processInfo.activeProcessorCount,
                    systemMemoryGB: memGB,
                    tierNote: "本机常开控制面中枢与 MPS/MLX 零延迟交互兜底"
                ),
                at: 0
            )
        }

        // Synthesize Tier 2 (HPC Slurm Thin Adapter) & Tier 3 (Colab CLI Thin Burst Adapter)
        if !mergedNodes.contains(where: { $0.tier == .tier2HpcSlurm }) {
            let hpcConfigured = Self.isHPCBurstTierConfigured()
            mergedNodes.append(
                FleetGPUNodeSnapshot(
                    nodeId: "tier2-hpc-slurm-adapter",
                    logicalNodeId: "hpc-slurm",
                    displayName: "HPC 科研集群批处理池 (Slurm)",
                    tier: .tier2HpcSlurm,
                    gpuApi: "cuda",
                    gpuName: "Multi-GPU A100 / 3090 / 96 GB PPU Batch Pool",
                    chipSpecSummary: hpcConfigured
                        ? "Slurm 批处理池已配置 · 通过 opl-fleet run --tier hpc 按需调度"
                        : "Thin Slurm Batch Adapter · >24 GB 大显存与长耗时离线批处理",
                    priority: 300,
                    host: "opl-fleet run --tier hpc",
                    wakeable: false,
                    powerState: hpcConfigured ? .online : .unconfigured,
                    vramUsedMiB: 0,
                    vramTotalMiB: 81_920,
                    vramFreeMiB: 81_920,
                    tierNote: "严守分层边界：预检空闲状态页 + BatchMode SSH sbatch 1-GPU 起步，禁常驻反向隧道"
                )
            )
        }

        if !mergedNodes.contains(where: { $0.tier == .tier3CloudColab }) {
            let colabInstalled = ["/opt/homebrew/bin/colab", "/usr/local/bin/colab", "\(FileManager.default.homeDirectoryForCurrentUser.path)/.local/bin/colab"]
                .contains { FileManager.default.isExecutableFile(atPath: $0) }
            mergedNodes.append(
                FleetGPUNodeSnapshot(
                    nodeId: "tier3-colab-burst-adapter",
                    logicalNodeId: "colab-burst",
                    displayName: "Google Colab 云端弹性突发",
                    tier: .tier3CloudColab,
                    gpuApi: "cuda",
                    gpuName: "Ephemeral T4 / L4 / A100 / H100 Runtime",
                    chipSpecSummary: colabInstalled
                        ? "google-colab-cli 已就绪 · colab run 一次性会话"
                        : "Thin Ephemeral Burst Adapter · 按需安装 google-colab-cli 启用",
                    priority: 150,
                    host: "opl-fleet run --tier colab",
                    wakeable: false,
                    powerState: colabInstalled ? .online : .unconfigured,
                    vramUsedMiB: 0,
                    vramTotalMiB: 40_960,
                    vramFreeMiB: 40_960,
                    tierNote: "跑完拉回产物即销毁会话，按 Compute Units 计费，严禁常驻化或用于私有/NSFW 流量"
                )
            )
        }

        result.nodes = mergedNodes
        return result
    }

    nonisolated internal static func isHPCBurstTierConfigured(
        env: [String: String] = ProcessInfo.processInfo.environment,
        registryDir: URL? = nil
    ) -> Bool {
        let envURL = (env["OPL_HPC_STATUS_URL"] ?? "").trimmingCharacters(in: .whitespacesAndNewlines)
        let envHost = (env["OPL_HPC_SSH_HOST"] ?? "").trimmingCharacters(in: .whitespacesAndNewlines)
        if !envURL.isEmpty && !envHost.isEmpty {
            return true
        }
        let dir = registryDir ?? discoverFleetRegistryDir()
        guard let dir,
              let data = try? Data(contentsOf: dir.appendingPathComponent("fleet.json")),
              let obj = try? JSONSerialization.jsonObject(with: data) as? [String: Any],
              let burst = obj["burst_tiers"] as? [String: Any],
              let hpc = burst["hpc"] as? [String: Any],
              let statusURL = hpc["status_url"] as? String,
              let sshHost = hpc["ssh_host"] as? String
        else {
            return false
        }
        return !statusURL.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
            && !sshHost.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
    }

    nonisolated private static func parseRuntimeBaseline(
        from healthData: Data?,
        currentSnapshot: FleetGPUSnapshotDocument?
    ) -> FleetRuntimeBaselineSummary {
        var comfyVer = currentSnapshot?.nodes
            .flatMap(\.services)
            .first(where: { $0.serviceId == "comfy" && ($0.runtimeVersion?.isEmpty == false) })?
            .runtimeVersion ?? "等待探活"
        var torchVer = "动态读取"
        var renderdVer = "动态读取"
        var allAligned = true

        if let healthData,
           let obj = try? JSONSerialization.jsonObject(with: healthData) as? [String: Any]
        {
            if let aligned = obj["all_online_aligned"] as? Bool {
                allAligned = aligned
            }
            if let auth = obj["authoritative_ref"] as? [String: Any],
               let rv = auth["renderd_version"] as? String, !rv.isEmpty
            {
                renderdVer = rv
            }
            if let ai = obj["ai_runtime_summary"] as? [String: Any] {
                if let cv = (ai["comfyui_versions"] as? [String])?.first, !cv.isEmpty {
                    comfyVer = cv
                }
                if let pv = (ai["pytorch_versions"] as? [String])?.first, !pv.isEmpty {
                    torchVer = pv
                }
            }
        }
        return FleetRuntimeBaselineSummary(
            comfyUIVersion: comfyVer,
            pytorchVersion: torchVer,
            idleUnloadPluginSummary: "opl_idle_unload · 180s 自释就绪",
            immichBaselineSummary: "WORKERS=1 · TTL=120s · ARENA=false",
            renderdVersion: renderdVer,
            allOnlineAligned: allAligned
        )
    }

    nonisolated private static func parseModelAlignmentRows(
        syncCheckData: Data?,
        upstreamData: Data?,
        nodeDisplayNames: [String: String],
        runtimeBaseline: FleetRuntimeBaselineSummary
    ) -> [FleetModelAlignmentRow] {
        var upstreamByModel: [String: (availableVersion: String?, updateAvailable: Bool)] = [:]
        if let upstreamData,
           let upObj = try? JSONSerialization.jsonObject(with: upstreamData) as? [String: Any],
           let items = (upObj["models"] as? [[String: Any]]) ?? (upObj["updates"] as? [[String: Any]])
        {
            for item in items {
                guard let ref = item["model_ref"] as? String else { continue }
                let hasUp = (item["update_available"] as? Bool) ?? false
                let latest = (item["latest_version"] as? String) ?? (item["upstream_latest"] as? String)
                upstreamByModel[ref] = (latest, hasUp)
            }
        }

        if let syncCheckData,
           let obj = try? JSONSerialization.jsonObject(with: syncCheckData) as? [String: Any],
           let modelsArr = obj["models"] as? [[String: Any]]
        {
            return modelsArr.compactMap { m -> FleetModelAlignmentRow? in
                guard let ref = m["model_ref"] as? String else { return nil }
                let ver = (m["version"] as? String) ?? ref.components(separatedBy: "@").last ?? "locked"
                let svc = (m["service_id"] as? String) ?? "comfy"
                let caps = (m["capabilities"] as? [String]) ?? []
                let groups = (m["target_groups"] as? [String]) ?? []
                let fileCount = (m["file_count"] as? Int) ?? 1
                let totalBytes = (m["total_bytes"] as? Int64)
                    ?? Int64((m["total_bytes"] as? Int) ?? 0)
                let upRepo = m["upstream_repo"] as? String

                var nodeDetails: [FleetModelNodeCheckDetail] = []
                if let nsMap = m["node_states"] as? [String: [String: Any]] {
                    for (nid, detail) in nsMap.sorted(by: { $0.key < $1.key }) {
                        let rawSt = ((detail["status"] as? String) ?? "aligned").lowercased()
                        let missing = (detail["missing_files"] as? [String]) ?? []
                        let mismatched = (detail["mismatched_files"] as? [String]) ?? []
                        let deprecated = (detail["deprecated_files"] as? [String]) ?? []
                        let state: FleetNodeModelAlignmentState = {
                            if !missing.isEmpty || !mismatched.isEmpty || rawSt == "drifted" || rawSt == "missing" {
                                return .drifted
                            }
                            if !deprecated.isEmpty || rawSt == "prunable_legacy" {
                                return .prunableLegacy
                            }
                            if rawSt == "sleeping" {
                                return .sleepingPending
                            }
                            if rawSt == "offline" || rawSt == "unreachable" {
                                return .unreachable
                            }
                            return .aligned
                        }()
                        nodeDetails.append(
                            FleetModelNodeCheckDetail(
                                nodeId: nid,
                                nodeDisplayName: nodeDisplayNames[nid] ?? nid,
                                status: state,
                                missingFiles: missing,
                                mismatchedFiles: mismatched,
                                deprecatedFiles: deprecated
                            )
                        )
                    }
                }

                let rtSummary: String = switch svc {
                case "comfy": "ComfyUI \(runtimeBaseline.comfyUIVersion) · \(runtimeBaseline.pytorchVersion)"
                case "tts": "opl-tts-cuda · 180s IdleTTL"
                case "rp-llm": "llama.cpp / systemd · 切离即停"
                case "immich-ml": "Immich ML · \(runtimeBaseline.immichBaselineSummary)"
                default: svc
                }

                let upInfo = upstreamByModel[ref]
                return FleetModelAlignmentRow(
                    modelRef: ref,
                    lockedVersion: ver,
                    serviceId: svc,
                    capabilities: caps,
                    targetGroups: groups,
                    fileCount: fileCount,
                    totalBytes: totalBytes,
                    runtimeSummary: rtSummary,
                    nodeStates: nodeDetails,
                    upstreamRepo: upRepo,
                    upstreamAvailableVersion: upInfo?.availableVersion,
                    upstreamUpdateAvailable: upInfo?.updateAvailable ?? false
                )
            }
        }

        // Fallback: direct read of models.lock.json when CLI has not run yet
        guard let dir = discoverFleetRegistryDir(),
              let data = try? Data(contentsOf: dir.appendingPathComponent("models.lock.json")),
              let obj = try? JSONSerialization.jsonObject(with: data) as? [String: Any],
              let modelsMap = obj["models"] as? [String: [String: Any]]
        else {
            return []
        }
        return modelsMap.keys.sorted().compactMap { key in
            guard let m = modelsMap[key] else { return nil }
            let ver = (m["version"] as? String) ?? "locked"
            let svc = (m["service_id"] as? String) ?? "comfy"
            let groups = (m["target_groups"] as? [String]) ?? []
            let files = (m["files"] as? [[String: Any]]) ?? []
            let bytes = files.reduce(Int64(0)) { acc, f in
                acc + ((f["bytes"] as? Int64) ?? Int64((f["bytes"] as? Int) ?? 0))
            }
            return FleetModelAlignmentRow(
                modelRef: key,
                lockedVersion: ver,
                serviceId: svc,
                capabilities: [],
                targetGroups: groups,
                fileCount: files.count,
                totalBytes: bytes,
                runtimeSummary: "ComfyUI \(runtimeBaseline.comfyUIVersion)",
                nodeStates: [],
                upstreamRepo: m["upstream_repo"] as? String,
                upstreamAvailableVersion: nil,
                upstreamUpdateAvailable: false
            )
        }
    }

    nonisolated public static func orderedCapabilityIds(from map: [String: FleetCapabilitySpec]) -> [String] {
        let preferred = [
            "image.anime_nsfw",
            "image.realistic_nsfw",
            "image.edit_nsfw",
            "tts.zh",
            "llm.rp_local",
            "immich-ml",
            "photo.restore",
        ]
        let extra = map.keys.filter { !preferred.contains($0) }.sorted()
        return preferred.filter { map[$0] != nil } + extra
    }

    nonisolated private static func defaultPort(for serviceId: String) -> Int {
        switch serviceId {
        case "comfy": return 28189
        case "tts": return 18940
        case "rp-llm": return 8080
        case "immich-ml": return 3003
        default: return 0
        }
    }

    nonisolated private static func defaultCapabilitySpecs() -> [String: FleetCapabilitySpec] {
        [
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
                defaultModelRef: "immich-clip-buffalo_l",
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
    }
}
#endif
