#if os(macOS)
import AppKit
import Foundation
import SwiftUI

@MainActor
public final class FleetGPUConsoleStore: ObservableObject {
    public static let shared = FleetGPUConsoleStore()
    public nonisolated static let modelSyncApplyTimeoutSeconds: TimeInterval = 1800.0
    nonisolated internal static let defaultFleetGatewayURL = URL(string: "http://127.0.0.1:18945")!

    @Published public var selectedTab: FleetGPUConsoleTab = .nodes
    @Published public var selectedNodeId: String?
    @Published public var selectedCapabilityId: String?
    @Published public var selectedModelRef: String?
    @Published public var searchQuery: String = ""
    @Published public var searchFocusToken: Int = 0
    @Published public var activityFilter: ActivityQuickFilter = .all
    @Published public var isLogDrawerExpanded: Bool = false
    @Published public var pendingPruneConfirmation: Bool = false
    @Published public var pendingLeaseReleaseTarget: FleetGPUActiveLease?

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
        case all = "all", gpuOnly = "gpu", activeOnly = "active", attentionOnly = "attention"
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
    internal func applySnapshotIfCurrent(generation: UInt64, document: FleetGPUSnapshotDocument, capabilities: [String: FleetCapabilitySpec] = [:], hostPayload: FleetHostSlotPayload? = nil) -> Bool {
        guard generation >= appliedSnapshotGeneration else { return false }
        appliedSnapshotGeneration = generation
        snapshot = Self.enrichSnapshotWithTiers(raw: document, hostPayload: hostPayload ?? latestHostPayload)
        if !capabilities.isEmpty { capabilitiesMap = capabilities }
        ensureValidSelections()
        return true
    }

    public init() { isStaticFixtureMode = false }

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
        self.selectedNodeId = fixtureSnapshot?.nodes.first(where: { $0.tier == .tier1LanCuda })?.nodeId ?? fixtureSnapshot?.nodes.first?.nodeId
        self.selectedCapabilityId = Self.orderedCapabilityIds(from: capabilities).first
        self.selectedModelRef = models.first?.modelRef
    }

    // MARK: - Lifecycle & Computed Projections

    public var isPollingActive: Bool { pollTimer != nil }

    public func setConsoleWindowVisibility(visible: Bool, miniaturized: Bool = false) {
        isConsoleWindowVisible = visible
        isConsoleWindowMiniaturized = miniaturized
        reconcilePollingLifecycle()
        if visible && !miniaturized && !isStaticFixtureMode {
            Task { @MainActor in
                await reloadFastSnapshot(forceDecode: true)
                if Date().timeIntervalSince(lastModelsReloadAt) > 20 { await refreshModelsAndRuns(checkUpstream: false) }
            }
        }
    }

    public func setPopoverFleetVisibility(_ visible: Bool) {
        isPopoverFleetVisible = visible
        reconcilePollingLifecycle()
        if visible && !isStaticFixtureMode { Task { @MainActor in await reloadFastSnapshot(forceDecode: false) } }
    }

    public func syncHostPayload(_ host: FleetHostSlotPayload?) {
        guard latestHostPayload != host else { return }
        latestHostPayload = host
        guard !isStaticFixtureMode, let current = snapshot else { return }
        snapshot = Self.enrichSnapshotWithTiers(raw: current, hostPayload: host)
        ensureValidSelections()
    }

    private func reconcilePollingLifecycle() {
        guard !isStaticFixtureMode else { return }
        let shouldPoll = (isConsoleWindowVisible && !isConsoleWindowMiniaturized) || isPopoverFleetVisible
        if shouldPoll && pollTimer == nil {
            pollTimer = Timer.scheduledTimer(withTimeInterval: 3.0, repeats: true) { [weak self] _ in
                Task { @MainActor [weak self] in await self?.reloadFastSnapshot(forceDecode: false) }
            }
        } else if !shouldPoll, let timer = pollTimer {
            timer.invalidate()
            pollTimer = nil
        }
    }

    public var allNodes: [FleetGPUNodeSnapshot] { snapshot?.nodes ?? [] }

    public func activeWaitingDemandTickets(now: Date = Date()) -> [FleetGPUDemandTicket] {
        (snapshot?.waitingDemand ?? [])
            .filter { ($0.liveRemainingSeconds(now: now) ?? 1) > 0 }
            .sorted { $0.priority != $1.priority ? $0.priority > $1.priority : $0.ticketId < $1.ticketId }
    }

    public func activeBalanceZone(now: Date = Date()) -> FleetGPUBalanceZoneSnapshot? {
        let tickets = activeWaitingDemandTickets(now: now)
        if let bz = snapshot?.balanceZone, bz.active || !bz.directives.isEmpty || !tickets.isEmpty { return bz }
        guard !tickets.isEmpty else { return nil }
        let svcs = Array(Set(tickets.map(\.serviceId).filter { !$0.isEmpty })).sorted()
        let caps = Array(Set(tickets.map(\.capability).filter { !$0.isEmpty })).sorted()
        return FleetGPUBalanceZoneSnapshot(active: true, reservedLanes: max(1, svcs.count), waitingServices: svcs, waitingCapabilities: caps)
    }

    public var orderedYieldDirectives: [FleetGPUYieldDirective] {
        (snapshot?.balanceZone?.directives ?? [:]).values.sorted {
            $0.heldCards != $1.heldCards ? $0.heldCards > $1.heldCards : $0.serviceId < $1.serviceId
        }
    }

    public func yieldDirective(forNodeId nodeId: String) -> FleetGPUYieldDirective? { orderedYieldDirectives.first { $0.yieldNodes.contains(nodeId) } }
    public func nodeDisplayTitle(for nodeId: String) -> String { allNodes.first(where: { $0.nodeId == nodeId })?.displayName ?? nodeId }

    public func dynamicYieldBannerSummary(now: Date = Date()) -> (headline: String, detail: String, modeBadge: String, reservedLanes: Int, yieldNodeTitles: [String], tickets: [FleetGPUDemandTicket])? {
        let tickets = activeWaitingDemandTickets(now: now)
        guard let bz = activeBalanceZone(now: now) else { return nil }
        let directives = orderedYieldDirectives
        guard bz.active || !directives.isEmpty || !tickets.isEmpty else { return nil }
        let targets: [String] = {
            if let d = directives.first, !d.waitingCapabilities.isEmpty { return d.waitingCapabilities }
            if !bz.waitingCapabilities.isEmpty { return bz.waitingCapabilities }
            let tc = Array(Set(tickets.map(\.capability).filter { !$0.isEmpty })).sorted()
            if !tc.isEmpty { return tc }
            return !bz.waitingServices.isEmpty ? bz.waitingServices : tickets.map(\.serviceId).filter { !$0.isEmpty }
        }()
        let targetLabel = targets.isEmpty ? "跨服务交互请求" : targets.joined(separator: " / ")
        if let dir = directives.first {
            let yieldTitles = dir.yieldNodes.map { nodeDisplayTitle(for: $0) }
            let clause = yieldTitles.isEmpty ? "" : "退让节点：\(yieldTitles.joined(separator: "、")) · "
            let isSingle = dir.yieldMode == "single_card_turn_yield" || dir.targetMaxCards == 0
            return (
                headline: isSingle
                    ? "动态避让中 · \(dir.serviceId) 将在当前分片结束后礼让 1 回合予 \(targetLabel)"
                    : "动态避让中 · \(dir.serviceId) 正在从 \(dir.heldCards) 卡缩容至 \(dir.targetMaxCards) 卡礼让 \(targetLabel)",
                detail: isSingle
                    ? "\(clause)单卡零强杀保护：待当前在算原子切片完成后自动释放并 --unload-self 归零显存。"
                    : "\(clause)保留 \(dir.targetMaxCards) 卡继续稳跑不中断，腾出卡待当片完成即 --unload-self 归零显存。",
                modeBadge: dir.modeBadgeLabel, reservedLanes: max(1, bz.reservedLanes), yieldNodeTitles: yieldTitles, tickets: tickets
            )
        }
        let lanes = max(1, bz.reservedLanes)
        return (
            headline: "动态平衡区已激活 · 已预留 \(lanes) 条算力通道礼让 \(targetLabel)",
            detail: "后台低优批次自动避让预留通道，并发广播 WoL 唤醒待命卡与轮询在途切片释放。",
            modeBadge: "平衡区预留 \(lanes) 通道", reservedLanes: lanes, yieldNodeTitles: bz.yieldNodes.map { nodeDisplayTitle(for: $0) }, tickets: tickets
        )
    }

    public var popoverCoreNodes: [FleetGPUNodeSnapshot] {
        allNodes.filter { $0.tier == .tier1LanCuda || $0.tier == .tier0Local }.sorted {
            if $0.tier != $1.tier { return $0.tier == .tier1LanCuda }
            return $0.priority != $1.priority ? $0.priority > $1.priority : $0.nodeId < $1.nodeId
        }
    }

    public func nodes(in tier: FleetComputeTier) -> [FleetGPUNodeSnapshot] {
        let q = searchQuery.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
        return allNodes.filter { node in
            guard node.tier == tier else { return false }
            guard !q.isEmpty else { return true }
            return [node.nodeId, node.logicalNodeId, node.displayName, node.gpuName ?? "", node.powerState.label, node.primaryHolderSummary].joined(separator: " ").lowercased().contains(q)
        }.sorted { $0.priority != $1.priority ? $0.priority > $1.priority : $0.displayName.localizedStandardCompare($1.displayName) == .orderedAscending }
    }

    public var selectedNode: FleetGPUNodeSnapshot? {
        selectedNodeId.flatMap { id in allNodes.first { $0.nodeId == id } } ?? allNodes.first { $0.tier == .tier1LanCuda } ?? allNodes.first
    }

    public func sixState(for node: FleetGPUNodeSnapshot, now: Date = Date()) -> FleetConsoleSixState {
        if let op = activeOperationTitle(forNode: node.nodeId) { return .asyncInProgress(operationTitle: op) }
        if let err = recoverableError { return .recoverableError(reason: err.reason, suggestion: err.suggestion) }
        if let snap = snapshot, snap.isStale(now: now, maxAgeSeconds: 90), node.tier == .tier1LanCuda { return .unconfiguredOrStale(lastObservedAt: snap.observedAt) }
        switch node.powerState {
        case .online: return .online(summary: node.primaryHolderSummary(now: now))
        case .sleeping: return .sleeping(expectedWakeSeconds: "35–45 秒")
        case .offline: return .offline(reason: "局域网 TCP 1.2s 预检未响应且未启用 WoL 唤醒，请检查主机电源、WSL2 端口转发或子网连通性。")
        case .unconfigured:
            return (node.tier == .tier2HpcSlurm || node.tier == .tier3CloudColab)
                ? .online(summary: node.tierNote ?? node.tier.boundaryDescription)
                : .unconfiguredOrStale(lastObservedAt: snapshot?.observedAt)
        }
    }

    public var capabilityMatrixItems: [FleetCapabilityMatrixItem] {
        let q = searchQuery.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
        let cudaAndLocal = allNodes.filter { $0.tier == .tier1LanCuda || $0.tier == .tier0Local }
        var effectiveCaps = capabilitiesMap.isEmpty ? Self.defaultCapabilitySpecs() : capabilitiesMap
        if effectiveCaps["immich-ml"] == nil {
            effectiveCaps["immich-ml"] = FleetCapabilitySpec(serviceId: "immich-ml", minVramGB: 4, allowedTiers: ["lan"], defaultModelRef: "immich-clip-buffalo_l", paramsProfile: "ttl_120s_arena_off", allowCloudFallback: false)
        }
        return Self.orderedCapabilityIds(from: effectiveCaps).compactMap { capId in
            guard let spec = effectiveCaps[capId] else { return nil }
            let cells = cudaAndLocal.compactMap { node -> FleetCapabilityDeploymentCell? in
                guard spec.allowedTiers.contains(node.tier == .tier0Local ? "local" : "lan") else { return nil }
                let svc = node.services.first { $0.serviceId == spec.serviceId } ?? FleetGPUServiceSnapshot(
                    serviceId: spec.serviceId, port: Self.defaultPort(for: spec.serviceId), kind: spec.serviceId,
                    endpoint: node.host.isEmpty ? "—" : "\(node.host):\(Self.defaultPort(for: spec.serviceId))",
                    online: false, state: .unloaded, vramTypicalGB: spec.minVramGB,
                    evictionPolicy: spec.serviceId == "immich-ml" ? "observe_and_avoid" : "cooperative_http"
                )
                let lease = node.activeLeases.first { ($0.capability == capId || $0.serviceId == spec.serviceId) && !$0.isExpiredOrOrphan() }
                let elig = svc.politeEvictEligibility(activeLeases: node.activeLeases, nodePower: node.powerState)
                return FleetCapabilityDeploymentCell(nodeId: node.nodeId, nodeDisplayName: node.displayName, powerState: node.powerState, service: svc, activeLease: lease, canPoliteEvict: elig.canEvict, evictTooltip: elig.reasonTooltip)
            }
            let item = FleetCapabilityMatrixItem(capabilityId: capId, spec: spec, deployments: cells)
            if !q.isEmpty && ![capId, item.title, spec.serviceId, spec.defaultModelRef ?? "", spec.paramsProfile ?? ""].joined(separator: " ").lowercased().contains(q) { return nil }
            return item
        }
    }

    public var selectedCapability: FleetCapabilityMatrixItem? {
        let items = capabilityMatrixItems
        return selectedCapabilityId.flatMap { id in items.first { $0.capabilityId == id } } ?? items.first
    }

    public var filteredModelRows: [FleetModelAlignmentRow] {
        let q = searchQuery.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
        guard !q.isEmpty else { return modelRows }
        return modelRows.filter { ([$0.modelRef, $0.lockedVersion, $0.serviceId, $0.runtimeSummary] + $0.capabilities).joined(separator: " ").lowercased().contains(q) }
    }

    public var totalPrunableDeprecatedFiles: [String] {
        var seen = Set<String>()
        return modelRows.flatMap { $0.nodeStates.flatMap { ns in ns.deprecatedFiles.map { "\(ns.nodeDisplayName): \($0)" } } }.filter { seen.insert($0).inserted }
    }

    public var allActiveLeases: [FleetGPUActiveLease] {
        allNodes.flatMap { node in
            node.activeLeases.map { var c = $0; c.nodeId = c.nodeId ?? node.nodeId; c.nodeDisplayName = c.nodeDisplayName ?? node.displayName; return c }
        }.sorted {
            if $0.isExpiredOrOrphan() != $1.isExpiredOrOrphan() { return !$0.isExpiredOrOrphan() }
            return $0.priority != $1.priority ? $0.priority > $1.priority : $0.leaseId < $1.leaseId
        }
    }

    public var filteredRuns: [FleetCoreRunRecord] {
        recentRuns.filter { rec in
            switch activityFilter {
            case .all: break
            case .gpuOnly: if !rec.isGPURelated { return false }
            case .activeOnly: if !["started", "running"].contains(rec.status.lowercased()) { return false }
            case .attentionOnly:
                if !(rec.timedOut || ["failed", "busy"].contains(rec.status.lowercased()) || (rec.exitCode ?? 0) != 0) { return false }
            }
            return rec.matchesSearch(searchQuery)
        }
    }

    public func switchTab(_ tab: FleetGPUConsoleTab) { selectedTab = tab }
    public func focusSearchField() { searchFocusToken &+= 1 }
    public func clearRecoverableError() { recoverableError = nil }
    public func clearStatusBanner() { statusBannerMessage = nil }
    public var isRefreshingAny: Bool { inFlightActions.contains("refresh:fresh") || inFlightActions.contains("models:check") }

    private func activeOperationTitle(forNode nodeId: String) -> String? {
        if inFlightActions.contains("wake:\(nodeId)") { return "发送局域网 WoL 唤醒包…" }
        if inFlightActions.contains("evict:\(nodeId)") { return "礼貌卸载空闲常驻显存…" }
        if inFlightActions.contains("probe:\(nodeId)") { return "直连探测节点实时显存…" }
        return nil
    }

    // MARK: - Unified Non-Blocking Actions

    private func runCLIAction(
        key: String,
        usePython: Bool,
        args: [String],
        timeout: TimeInterval,
        commandLabel: String,
        successTitle: String,
        failureTitle: String,
        successBanner: String,
        errorReasonPrefix: String,
        errorSuggestion: String,
        openLogDrawer: Bool = false,
        onSuccess: ((CLIExecResult) async -> Void)? = nil
    ) async {
        guard !inFlightActions.contains(key) else { return }
        inFlightActions.insert(key)
        recoverableError = nil
        if openLogDrawer { isLogDrawerExpanded = true }
        defer { inFlightActions.remove(key) }
        let res = usePython ? await Self.runFleetPythonAsync(args, timeout: timeout) : await Self.runFleetCoreAsync(args, timeout: timeout)
        if res.exitCode == 0 {
            statusBannerMessage = successBanner
            appendLog(title: successTitle, command: commandLabel, durationMs: res.durationMs, succeeded: true, detail: res.compactStdoutPreview)
            await onSuccess?(res)
        } else {
            recoverableError = (reason: "\(errorReasonPrefix)（\(res.humanErrorSummary)）", suggestion: errorSuggestion)
            appendLog(title: failureTitle, command: commandLabel, durationMs: res.durationMs, succeeded: false, detail: res.humanErrorSummary)
        }
    }

    public func reloadFastSnapshot(forceDecode: Bool) async {
        guard !isStaticFixtureMode else { return }
        let reqGen = nextSnapshotRequestGeneration()
        let env = ProcessInfo.processInfo.environment
        let explicitPath = env["OPL_FLEET_GPU_SNAPSHOT_PATH"]?.trimmingCharacters(in: .whitespacesAndNewlines) ?? ""
        let gwDisabled = env["OPL_FLEET_GATEWAY_DISABLE"]?.trimmingCharacters(in: .whitespacesAndNewlines) == "1"
        let hostCopy = latestHostPayload
        if explicitPath.isEmpty && !gwDisabled, let decoded = await Self.fetchGatewayStatus(), !decoded.nodes.isEmpty {
            let caps = (capabilitiesMap.isEmpty || forceDecode) ? await Task.detached(priority: .utility) { Self.readCapabilitiesFromDisk() }.value : [:]
            guard reqGen >= appliedSnapshotGeneration else { return }
            applySnapshotIfCurrent(generation: reqGen, document: decoded, capabilities: caps, hostPayload: hostCopy)
            return
        }
        guard reqGen >= appliedSnapshotGeneration else { return }
        let snapURL = Self.resolveGPUSnapshotURL(), prevMtime = lastSnapshotMtime
        let outcome = await Task.detached(priority: .userInitiated) { () -> (Date?, FleetGPUSnapshotDocument?, [String: FleetCapabilitySpec])? in
            let fm = FileManager.default
            guard fm.fileExists(atPath: snapURL.path) else { return nil }
            let mtime = (try? fm.attributesOfItem(atPath: snapURL.path))?[.modificationDate] as? Date
            if !forceDecode, let mtime, let prevMtime, mtime == prevMtime { return (mtime, nil, [:]) }
            guard let data = try? Data(contentsOf: snapURL), let decoded = try? JSONDecoder().decode(FleetGPUSnapshotDocument.self, from: data) else { return nil }
            return (mtime, decoded, Self.readCapabilitiesFromDisk())
        }.value
        guard reqGen >= appliedSnapshotGeneration else { return }
        if let (mtime, decodedOpt, caps) = outcome {
            lastSnapshotMtime = mtime
            if let decoded = decodedOpt { applySnapshotIfCurrent(generation: reqGen, document: decoded, capabilities: caps, hostPayload: hostCopy) }
        } else if snapshot == nil {
            await forceFreshRefresh()
        }
    }

    public func forceFreshRefresh() async {
        guard !isStaticFixtureMode else { statusBannerMessage = "已完成全舰队实时显存与服务探活"; return }
        let reqGen = nextSnapshotRequestGeneration(), hostCopy = latestHostPayload
        let key = "refresh:fresh"
        guard !inFlightActions.contains(key) else { return }
        inFlightActions.insert(key); recoverableError = nil; defer { inFlightActions.remove(key) }
        let res = await Self.runFleetCoreAsync(["gpu", "status", "--fresh"], timeout: 10.0)
        if let out = res.stdoutData, let decoded = try? JSONDecoder().decode(FleetGPUSnapshotDocument.self, from: out) {
            let caps = await Task.detached(priority: .utility) { Self.readCapabilitiesFromDisk() }.value
            if applySnapshotIfCurrent(generation: reqGen, document: decoded, capabilities: caps, hostPayload: hostCopy) {
                appendLog(title: "强制穿透缓存探活完成", command: "opl-fleet-core gpu status --fresh", durationMs: res.durationMs, succeeded: true, detail: "成功刷新 \(decoded.nodes.count) 台 CUDA 节点实时显存与服务驻留快照。")
            }
            await refreshModelsAndRuns(checkUpstream: false)
        } else {
            recoverableError = (reason: "实时 GPU 探活未能完成（\(res.humanErrorSummary)）", suggestion: "请确认 ~/.local/bin/opl-fleet-core 已安装且当前机器已配置 Fleet 注册表，随后点击「重试」或按 ⌘R。")
            appendLog(title: "实时 GPU 探活失败", command: "opl-fleet-core gpu status --fresh", durationMs: res.durationMs, succeeded: false, detail: res.humanErrorSummary)
        }
    }

    public func evictIdleVRAM(nodeId: String, serviceTitle: String? = nil) async {
        if let node = allNodes.first(where: { $0.nodeId == nodeId }), node.evictableWarmServices.isEmpty, node.hasBusyInference {
            recoverableError = (reason: "已拦截卸载请求：目标节点存在正在执行的推理或活跃租约", suggestion: "遵循工程红线 2（禁止打断忙中推理），请等待当前任务完成或归还过期租约后再释放空闲显存。")
            return
        }
        guard !isStaticFixtureMode else { statusBannerMessage = "已礼貌释放 \(nodeId) 上的空闲热驻留显存"; return }
        await runCLIAction(
            key: "evict:\(nodeId)", usePython: false, args: ["gpu", "evict", "--node", nodeId, "--force-idle-only"], timeout: 12.0,
            commandLabel: "opl-fleet-core gpu evict --node \(nodeId) --force-idle-only",
            successTitle: "礼貌卸载空闲显存完成", failureTitle: "礼貌卸载空闲显存失败",
            successBanner: "已安全回收 \(serviceTitle ?? nodeId) 的空闲显存（忙中服务未受影响）",
            errorReasonPrefix: "释放空闲显存未成功", errorSuggestion: "对端服务可能刚进入推理繁忙态（409 保护）或网络短暂抖动，请按 ⌘R 刷新确认最新状态。",
            onSuccess: { [weak self] _ in await self?.reloadFastSnapshot(forceDecode: true) }
        )
    }

    public func wakeNode(nodeId: String) async {
        guard !isStaticFixtureMode else { statusBannerMessage = "已发送 WoL 魔术包，预计 35–45 秒恢复在线"; return }
        await runCLIAction(
            key: "wake:\(nodeId)", usePython: true, args: ["power", "wake", nodeId, "--wait", "0"], timeout: 10.0,
            commandLabel: "opl-fleet power wake \(nodeId) --wait 0",
            successTitle: "发送 WoL 远程唤醒指令", failureTitle: "WoL 远程唤醒失败",
            successBanner: "已向 \(nodeId) 发送局域网 WoL 唤醒包（预计 35–45 秒恢复 CUDA 端口）",
            errorReasonPrefix: "发送远程唤醒指令失败", errorSuggestion: "请检查该节点 routes.json 中是否已配置 power_control MAC 地址与局域网广播路由。",
            onSuccess: { [weak self] _ in
                Task { @MainActor [weak self] in
                    for delaySec in [6, 16, 32, 44] {
                        try? await Task.sleep(for: .seconds(delaySec))
                        guard let self, self.isConsoleWindowVisible || self.isPopoverFleetVisible else { return }
                        await self.forceFreshRefresh()
                    }
                }
            }
        )
    }

    public func probeSingleNode(nodeId: String) async {
        guard !isStaticFixtureMode else { statusBannerMessage = "节点 \(nodeId) 服务探活响应正常"; return }
        await runCLIAction(
            key: "probe:\(nodeId)", usePython: false, args: ["gpu", "status", "--fresh", "--node", nodeId], timeout: 8.0,
            commandLabel: "opl-fleet-core gpu status --fresh --node \(nodeId)",
            successTitle: "单节点服务实时探活", failureTitle: "单节点服务实时探活失败",
            successBanner: "节点 \(nodeId) 实时探活完成",
            errorReasonPrefix: "节点 \(nodeId) 探活失败", errorSuggestion: "请检查目标主机是否处于 S4 休眠或端口转发尚未就绪。",
            onSuccess: { [weak self] _ in await self?.reloadFastSnapshot(forceDecode: true) }
        )
    }

    public func refreshModelsAndRuns(checkUpstream: Bool) async {
        guard !isStaticFixtureMode else { return }
        let key = checkUpstream ? "models:upstream" : "models:check"
        guard !inFlightActions.contains(key) else { return }
        inFlightActions.insert(key); defer { inFlightActions.remove(key) }
        lastModelsReloadAt = Date()
        let nodeNames = Dictionary(uniqueKeysWithValues: allNodes.map { ($0.nodeId, $0.displayName) })
        async let syncRes = Self.runFleetPythonAsync(["model", "sync", "--check"], timeout: 15.0)
        async let healthRes = Self.runFleetPythonAsync(["workload", "health"], timeout: 12.0)
        async let runsRes = Self.runFleetCoreAsync(["runs", "--limit", "40"], timeout: 8.0)
        async let upstreamRes: CLIExecResult? = checkUpstream ? await Self.runFleetPythonAsync(["model", "check-updates"], timeout: 20.0) : nil
        let (syncOut, healthOut, runsOut, upOut) = await (syncRes, healthRes, runsRes, upstreamRes)
        if let runsData = runsOut.stdoutData, let env = try? JSONDecoder().decode(FleetCoreRunsEnvelope.self, from: runsData) { recentRuns = env.runs }
        let health = Self.parseRuntimeBaseline(from: healthOut.stdoutData, currentSnapshot: snapshot)
        runtimeBaseline = health
        let parsedModels = Self.parseModelAlignmentRows(syncCheckData: syncOut.stdoutData, upstreamData: upOut?.stdoutData, nodeDisplayNames: nodeNames, runtimeBaseline: health)
        if !parsedModels.isEmpty { modelRows = parsedModels; if selectedModelRef == nil { selectedModelRef = parsedModels.first?.modelRef } }
        if checkUpstream, let upOut {
            isLogDrawerExpanded = true
            if upOut.exitCode == 0 {
                statusBannerMessage = "上游模型版本只读巡检完成（仅供人工审阅，绝不自动热升级权重）"
                appendLog(title: "上游模型版本雷达只读探测完成", command: "opl-fleet model check-updates", durationMs: upOut.durationMs, succeeded: true, detail: upOut.compactStdoutPreview)
            } else {
                recoverableError = (reason: "检查上游模型更新未完成（\(upOut.humanErrorSummary)）", suggestion: "网络或上游仓库 API 可能暂时限流，本地锁定权重不受影响，可稍后重试。")
            }
        }
    }

    public func syncMissingModels() async {
        guard !isStaticFixtureMode else { statusBannerMessage = "已触发局域网/NAS 优先缺失模型对齐同步"; return }
        await runCLIAction(
            key: "models:sync-apply", usePython: true, args: ["model", "sync", "--apply"], timeout: Self.modelSyncApplyTimeoutSeconds,
            commandLabel: "opl-fleet model sync --apply",
            successTitle: "同步缺失节点模型权重完成", failureTitle: "同步缺失节点模型权重失败",
            successBanner: "缺失模型权重已完成局域网/缓存对齐并校验 SHA-256",
            errorReasonPrefix: "模型同步未完成", errorSuggestion: "若部分节点处于 S4 休眠，请先唤醒对应节点后再执行「同步缺失节点」。",
            openLogDrawer: true, onSuccess: { [weak self] _ in await self?.refreshModelsAndRuns(checkUpstream: false) }
        )
    }

    public func confirmAndPruneDeprecatedWeights() async {
        pendingPruneConfirmation = false
        guard !isStaticFixtureMode else { statusBannerMessage = "已清理已淘汰的旧版模型权重"; return }
        await runCLIAction(
            key: "models:prune", usePython: true, args: ["model", "sync", "--prune-deprecated"], timeout: 60.0,
            commandLabel: "opl-fleet model sync --prune-deprecated",
            successTitle: "清理废弃旧版模型权重完成", failureTitle: "清理废弃旧版模型权重失败",
            successBanner: "已安全清理所有在线节点上的废弃模型权重",
            errorReasonPrefix: "清理废弃权重未完成", errorSuggestion: "请查看下方日志抽屉了解具体节点响应，确保目标节点无活跃文件占用后重试。",
            openLogDrawer: true, onSuccess: { [weak self] _ in await self?.refreshModelsAndRuns(checkUpstream: false) }
        )
    }

    public func confirmAndReleaseLease(_ lease: FleetGPUActiveLease) async {
        pendingLeaseReleaseTarget = nil
        guard let nodeId = lease.nodeId, !nodeId.isEmpty else { return }
        guard !isStaticFixtureMode else { statusBannerMessage = "已归还节点 \(nodeId) 上的租约 \(lease.ownerTask)"; return }
        let key = "lease:release:\(lease.leaseId)"
        guard !inFlightActions.contains(key) else { return }
        inFlightActions.insert(key); recoverableError = nil; defer { inFlightActions.remove(key) }
        let gwDisabled = ProcessInfo.processInfo.environment["OPL_FLEET_GATEWAY_DISABLE"]?.trimmingCharacters(in: .whitespacesAndNewlines) == "1"
        if let nonce = lease.nonce, !nonce.isEmpty, !gwDisabled {
            let gwURL = Self.resolveFleetGatewayURL()
            let gw = await Self.releaseLeaseViaGateway(nodeId: nodeId, lease: lease, gatewayURL: gwURL)
            if gw.handled {
                let cmd = "POST \(gwURL.absoluteString)/v1/leases/release"
                if gw.succeeded {
                    statusBannerMessage = "已安全归还租约 \(lease.ownerTask)"
                    appendLog(title: "手动归还租约成功", command: cmd, durationMs: gw.durationMs, succeeded: true, detail: gw.detail)
                    await reloadFastSnapshot(forceDecode: true)
                } else {
                    recoverableError = (reason: "手动归还租约未通过 CAS 校验（\(gw.detail)）", suggestion: "活跃租约需持有原始 nonce 才允许归还；若为过期孤儿租约，下次申请或过期回收将自动清理。")
                    appendLog(title: "手动归还租约被拒绝", command: cmd, durationMs: gw.durationMs, succeeded: false, detail: gw.detail)
                }
                return
            }
        }
        let hasNonce = lease.nonce.map { !$0.isEmpty } ?? false
        let args = hasNonce ? ["cap", "release", "--node", nodeId, "--lease-id", lease.leaseId, "--generation", "\(lease.generation)", "--nonce", lease.nonce!, "--owner-task", lease.ownerTask] : ["lease", "release", nodeId, "--lease-id", lease.leaseId]
        let cmdLabel = hasNonce ? "opl-fleet-core cap release --node \(nodeId) --lease-id \(lease.leaseId)" : "opl-fleet-core lease release \(nodeId) --lease-id \(lease.leaseId)"
        let res = await Self.runFleetCoreAsync(args, timeout: 8.0)
        if res.exitCode == 0 {
            statusBannerMessage = "已安全归还租约 \(lease.ownerTask)"
            appendLog(title: "手动归还租约成功", command: cmdLabel, durationMs: res.durationMs, succeeded: true, detail: res.compactStdoutPreview)
            await forceFreshRefresh()
        } else {
            if (await Self.runFleetPythonAsync(["lease", "show"], timeout: 8.0)).exitCode == 0 { await forceFreshRefresh() }
            recoverableError = (reason: "手动归还租约未通过 CAS 校验（\(res.humanErrorSummary)）", suggestion: "活跃租约需持有原始 nonce 才允许归还；若为过期孤儿租约，下次申请或过期回收将自动清理。")
            appendLog(title: "手动归还租约被拒绝", command: cmdLabel, durationMs: res.durationMs, succeeded: false, detail: res.humanErrorSummary)
        }
    }

    public func copySSHTarget(for node: FleetGPUNodeSnapshot) {
        let target = node.sshTarget ?? (node.host.isEmpty ? node.nodeId : "ssh \(node.host)")
        let command = target.hasPrefix("ssh ") ? target : "ssh \(target)"
        NSPasteboard.general.clearContents(); NSPasteboard.general.setString(command, forType: .string)
        statusBannerMessage = "已复制 SSH 连接命令：\(command)"
    }

    public func openTerminalForNode(_ node: FleetGPUNodeSnapshot) {
        copySSHTarget(for: node)
        if let url = NSWorkspace.shared.urlForApplication(withBundleIdentifier: "com.apple.Terminal") {
            let cfg = NSWorkspace.OpenConfiguration(); cfg.activates = true
            NSWorkspace.shared.openApplication(at: url, configuration: cfg, completionHandler: nil)
        }
    }

    public func copyEndpoint(_ endpoint: String) {
        guard !endpoint.isEmpty, endpoint != "—" else { return }
        NSPasteboard.general.clearContents(); NSPasteboard.general.setString(endpoint, forType: .string)
        statusBannerMessage = "已复制服务端点：\(endpoint)"
    }

    private func ensureValidSelections() {
        let nodes = allNodes
        if selectedNodeId == nil || !nodes.contains(where: { $0.nodeId == selectedNodeId }) {
            selectedNodeId = nodes.first(where: { $0.tier == .tier1LanCuda })?.nodeId ?? nodes.first?.nodeId
        }
        let caps = capabilityMatrixItems
        if selectedCapabilityId == nil || !caps.contains(where: { $0.capabilityId == selectedCapabilityId }) { selectedCapabilityId = caps.first?.capabilityId }
        if selectedModelRef == nil || !modelRows.contains(where: { $0.modelRef == selectedModelRef }) { selectedModelRef = modelRows.first?.modelRef }
    }

    private func appendLog(title: String, command: String, durationMs: Int, succeeded: Bool, detail: String) {
        logs.insert(FleetConsoleLogEntry(title: title, commandLabel: command, durationMs: durationMs, succeeded: succeeded, detail: detail), at: 0)
        if logs.count > 40 { logs.removeLast(logs.count - 40) }
    }

    // MARK: - Subprocess & HTTP Helpers

    private struct CLIExecResult: Sendable {
        let exitCode: Int32; let stdout: String; let stderr: String; let durationMs: Int
        var stdoutData: Data? { let t = stdout.trimmingCharacters(in: .whitespacesAndNewlines); return t.isEmpty ? nil : t.data(using: .utf8) }
        var compactStdoutPreview: String {
            let clean = stdout.components(separatedBy: .whitespacesAndNewlines).filter { !$0.isEmpty }.joined(separator: " ")
            return clean.isEmpty ? "执行成功（0 输出）" : (clean.count > 220 ? String(clean.prefix(219)) + "…" : clean)
        }
        var humanErrorSummary: String {
            for c in [stderr, stdout] {
                if let d = c.data(using: .utf8), let obj = try? JSONSerialization.jsonObject(with: d) as? [String: Any] {
                    if let m = obj["message"] as? String, !m.isEmpty { return m }
                    if let e = obj["error"] as? String, !e.isEmpty { return e }
                }
            }
            let raw = (stderr.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty ? stdout : stderr).components(separatedBy: .whitespacesAndNewlines).filter { !$0.isEmpty }.joined(separator: " ")
            return raw.isEmpty ? "退出码 \(exitCode)" : (raw.count > 140 ? String(raw.prefix(139)) + "…" : raw)
        }
    }

    nonisolated internal static func resolveFleetGatewayURL(environment: [String: String] = ProcessInfo.processInfo.environment, homeDirectory: URL = FileManager.default.homeDirectoryForCurrentUser) -> URL {
        if let raw = environment["OPL_FLEET_GATEWAY_URL"]?.trimmingCharacters(in: .whitespacesAndNewlines), !raw.isEmpty, case .success(let v) = MatrixDeepLinkRouter.validateLoopbackOrigin(raw) { return v }
        if let content = try? String(contentsOf: homeDirectory.appendingPathComponent(".config/opl/node.toml"), encoding: .utf8) {
            for line in content.components(separatedBy: .newlines) {
                let t = line.trimmingCharacters(in: .whitespaces)
                guard !t.hasPrefix("#"), let eq = t.firstIndex(of: "="), t[..<eq].trimmingCharacters(in: .whitespaces) == "fleet_gateway_url" else { continue }
                let rhs = t[t.index(after: eq)...].trimmingCharacters(in: .whitespaces).trimmingCharacters(in: CharacterSet(charactersIn: "\"'"))
                if !rhs.isEmpty, case .success(let v) = MatrixDeepLinkRouter.validateLoopbackOrigin(rhs) { return v }
            }
        }
        return defaultFleetGatewayURL
    }

    nonisolated private static let sharedLoopbackSession: URLSession = {
        let cfg = URLSessionConfiguration.ephemeral
        cfg.connectionProxyDictionary = [:]; cfg.urlCache = nil; cfg.requestCachePolicy = .reloadIgnoringLocalCacheData
        cfg.httpMaximumConnectionsPerHost = 4; cfg.timeoutIntervalForRequest = 10.0; cfg.timeoutIntervalForResource = 15.0
        return URLSession(configuration: cfg)
    }()

    nonisolated internal static func fetchGatewayStatus(gatewayURL: URL? = nil, timeout: TimeInterval = 1.5, session: URLSession? = nil) async -> FleetGPUSnapshotDocument? {
        guard case .success(let base) = MatrixDeepLinkRouter.validateLoopbackOrigin((gatewayURL ?? resolveFleetGatewayURL()).absoluteString) else { return nil }
        var req = URLRequest(url: base.appendingPathComponent("v1/status"), timeoutInterval: timeout)
        req.setValue("application/json", forHTTPHeaderField: "Accept")
        do {
            let (data, resp) = try await (session ?? sharedLoopbackSession).data(for: req)
            guard (resp as? HTTPURLResponse)?.statusCode == 200 else { return nil }
            var decoded = try JSONDecoder().decode(FleetGPUSnapshotDocument.self, from: data)
            if decoded.snapshotSource == "cache" { decoded.snapshotSource = "gateway" }
            return decoded
        } catch { return nil }
    }

    nonisolated internal static func releaseLeaseViaGateway(nodeId: String, lease: FleetGPUActiveLease, gatewayURL: URL? = nil, timeout: TimeInterval = 5.0, session: URLSession? = nil) async -> (handled: Bool, succeeded: Bool, statusCode: Int, durationMs: Int, detail: String) {
        let nonce = lease.nonce?.trimmingCharacters(in: .whitespacesAndNewlines) ?? ""
        guard !nonce.isEmpty else { return (false, false, 0, 0, "missing nonce") }
        guard case .success(let base) = MatrixDeepLinkRouter.validateLoopbackOrigin((gatewayURL ?? resolveFleetGatewayURL()).absoluteString) else { return (true, false, 0, 0, "已拦截非回环网关地址，拒绝发送 CAS nonce") }
        guard let bodyData = try? JSONSerialization.data(withJSONObject: ["lease_id": lease.leaseId, "node_id": nodeId, "generation": lease.generation, "nonce": nonce, "owner_task": lease.ownerTask]) else { return (false, false, 0, 0, "failed to encode release payload") }
        var req = URLRequest(url: base.appendingPathComponent("v1/leases/release"), timeoutInterval: timeout)
        req.httpMethod = "POST"; req.httpBody = bodyData
        req.setValue("application/json", forHTTPHeaderField: "Content-Type"); req.setValue("application/json", forHTTPHeaderField: "Accept")
        let t0 = Date()
        do {
            let (data, resp) = try await (session ?? sharedLoopbackSession).data(for: req)
            let ms = Int(Date().timeIntervalSince(t0) * 1000)
            guard let http = resp as? HTTPURLResponse else { return (false, false, 0, ms, "non-HTTP response") }
            let code = http.statusCode, parsed = (try? JSONSerialization.jsonObject(with: data)) as? [String: Any]
            let rawText = String(data: data, encoding: .utf8)?.components(separatedBy: .whitespacesAndNewlines).filter { !$0.isEmpty }.joined(separator: " ") ?? ""
            let preview = rawText.count > 220 ? String(rawText.prefix(219)) + "…" : rawText
            if code == 200 && (parsed?["ok"] as? Bool) == true { return (true, true, code, ms, preview.isEmpty ? "归还成功" : preview) }
            let fallbackMsg = preview.isEmpty ? "HTTP \(code)" : preview
            let msg = (parsed?["message"] as? String)
                ?? (parsed?["error"] as? String)
                ?? (parsed?["error_code"] as? String)
                ?? fallbackMsg
            return ([400, 404, 409].contains(code), false, code, ms, msg)
        } catch {
            return (false, false, 0, Int(Date().timeIntervalSince(t0) * 1000), error.localizedDescription)
        }
    }

    nonisolated private static func resolveGPUSnapshotURL() -> URL {
        if let e = ProcessInfo.processInfo.environment["OPL_FLEET_GPU_SNAPSHOT_PATH"]?.trimmingCharacters(in: .whitespacesAndNewlines), !e.isEmpty { return URL(fileURLWithPath: (e as NSString).expandingTildeInPath) }
        return FileManager.default.homeDirectoryForCurrentUser.appendingPathComponent(".local/state/opl-fleet/gpu_status_snapshot.json")
    }

    nonisolated private static func discoverFleetRegistryDir() -> URL? {
        let fm = FileManager.default, home = fm.homeDirectoryForCurrentUser
        if let e = ProcessInfo.processInfo.environment["OPL_FLEET_REGISTRY_DIR"]?.trimmingCharacters(in: .whitespacesAndNewlines), !e.isEmpty {
            let u = URL(fileURLWithPath: (e as NSString).expandingTildeInPath)
            if fm.fileExists(atPath: u.appendingPathComponent("nodes.json").path) { return u }
        }
        if let data = try? Data(contentsOf: home.appendingPathComponent(".config/opl-flow/instance.json")),
           let obj = try? JSONSerialization.jsonObject(with: data) as? [String: Any],
           let root = (obj["instance_root"] as? String) ?? (obj["path"] as? String) {
            let u = URL(fileURLWithPath: (root as NSString).expandingTildeInPath).appendingPathComponent("fleet")
            if fm.fileExists(atPath: u.appendingPathComponent("nodes.json").path) { return u }
        }
        for child in (try? fm.contentsOfDirectory(at: home.appendingPathComponent("workspace"), includingPropertiesForKeys: nil)) ?? [] where child.lastPathComponent.hasPrefix("opl-instance-") {
            let u = child.appendingPathComponent("fleet")
            if fm.fileExists(atPath: u.appendingPathComponent("nodes.json").path) { return u }
        }
        return nil
    }

    nonisolated private static func readCapabilitiesFromDisk() -> [String: FleetCapabilitySpec] {
        var specs = defaultCapabilitySpecs()
        if let dir = discoverFleetRegistryDir(), let data = try? Data(contentsOf: dir.appendingPathComponent("capabilities.json")), let doc = try? JSONDecoder().decode(FleetCapabilitiesDocument.self, from: data) {
            for (k, v) in doc.capabilities { specs[k] = v }
        }
        if specs["immich-ml"] == nil {
            specs["immich-ml"] = FleetCapabilitySpec(serviceId: "immich-ml", minVramGB: 4, allowedTiers: ["lan"], defaultModelRef: "immich-clip-buffalo_l", paramsProfile: "ttl_120s_arena_off", allowCloudFallback: false)
        }
        return specs
    }

    nonisolated private static func runCLIAsync(envKey: String, candidates: [String], label: String, args: [String], timeout: TimeInterval) async -> CLIExecResult {
        await Task.detached(priority: .userInitiated) {
            let home = FileManager.default.homeDirectoryForCurrentUser.path
            let all = ([ProcessInfo.processInfo.environment[envKey]].compactMap { $0 } + candidates.map { $0.replacingOccurrences(of: "~", with: home) })
            guard let bin = all.first(where: { FileManager.default.isExecutableFile(atPath: $0) }) else {
                return CLIExecResult(exitCode: 127, stdout: "", stderr: "未找到可执行文件 \(label)", durationMs: 0)
            }
            var env = ProcessInfo.processInfo.environment
            env["PATH"] = "\(home)/.local/bin:/opt/homebrew/bin:/usr/local/bin:/usr/bin:/bin:\(env["PATH"] ?? "")"
            let t0 = Date()
            guard let out = EmbeddedLifecycle.captureProcessOutput(URL(fileURLWithPath: bin), arguments: args, environment: env, timeoutSeconds: timeout) else {
                return CLIExecResult(exitCode: -1, stdout: "", stderr: "命令超时或无法启动进程", durationMs: Int(Date().timeIntervalSince(t0) * 1000))
            }
            return CLIExecResult(exitCode: out.terminationStatus, stdout: out.stdout, stderr: out.stderr, durationMs: Int(Date().timeIntervalSince(t0) * 1000))
        }.value
    }

    nonisolated private static func runFleetCoreAsync(_ args: [String], timeout: TimeInterval) async -> CLIExecResult {
        await runCLIAsync(envKey: "OPL_FLEET_CORE_BIN", candidates: ["~/.local/bin/opl-fleet-core", "~/workspace/opl-flow/native/opl-fleet-core/target/release/opl-fleet-core"], label: "opl-fleet-core", args: args, timeout: timeout)
    }

    nonisolated private static func runFleetPythonAsync(_ args: [String], timeout: TimeInterval) async -> CLIExecResult {
        await runCLIAsync(envKey: "OPL_FLEET_BIN", candidates: ["~/.local/bin/opl-fleet", "~/workspace/opl-flow/scripts/opl_fleet.py"], label: "opl-fleet", args: args, timeout: timeout)
    }

    nonisolated internal static func enrichSnapshotWithTiers(raw: FleetGPUSnapshotDocument, hostPayload: FleetHostSlotPayload?) -> FleetGPUSnapshotDocument {
        var result = raw
        let localMemGB = max(16, Int(ProcessInfo.processInfo.physicalMemory / (1024 * 1024 * 1024)))
        let localCores = ProcessInfo.processInfo.activeProcessorCount
        var mergedNodes: [FleetGPUNodeSnapshot] = raw.nodes.map { node in
            var copy = node
            let match = hostPayload?.nodes.first { $0.nodeId == node.nodeId || $0.nodeId == node.logicalNodeId || (node.tier == .tier0Local && $0.isLocal) }
            if let match {
                copy.cpuCores = copy.cpuCores ?? match.cpuCores
                copy.systemMemoryGB = copy.systemMemoryGB ?? match.memoryGb
                if (copy.gpuName ?? "").isEmpty, let gs = match.gpuSummary, !gs.isEmpty { copy.gpuName = gs }
            }
            if copy.tier == .tier0Local {
                let effMem = copy.systemMemoryGB ?? localMemGB
                copy.cpuCores = copy.cpuCores ?? localCores; copy.systemMemoryGB = effMem
                if (copy.gpuName ?? "").isEmpty { copy.gpuName = "Apple Silicon Unified GPU (MPS / MLX)" }
                if copy.vramTotalMiB <= 0 { copy.vramTotalMiB = effMem * 1024 }
                if copy.vramFreeMiB <= 0 { copy.vramFreeMiB = max(0, copy.vramTotalMiB - copy.vramUsedMiB) }
                copy.chipSpecSummary = copy.chipSpecSummary ?? "\(copy.cpuCores ?? localCores)-Core Apple Silicon · \(effMem) GB 统一内存"
                copy.tierNote = copy.tierNote ?? "本机常开控制面中枢与 MPS/MLX 零延迟交互兜底"
            } else if let match, copy.chipSpecSummary == nil {
                let parts = [match.cpuCores.map { "\($0)-Core CPU" }, match.memoryGb.map { "\($0) GB RAM" }, copy.gpuName].compactMap { $0 }
                if !parts.isEmpty { copy.chipSpecSummary = parts.joined(separator: " · ") }
            }
            return copy
        }
        if let hostNodes = hostPayload?.nodes {
            for hn in hostNodes where hn.isLocal || hn.labels.contains("apple-silicon") || hn.labels.contains("macos") {
                guard !mergedNodes.contains(where: { $0.nodeId == hn.nodeId || $0.logicalNodeId == hn.nodeId || ($0.tier == .tier0Local && hn.isLocal) }) else { continue }
                let memGB = hn.memoryGb ?? localMemGB, totalMiB = max(16, memGB) * 1024
                mergedNodes.append(FleetGPUNodeSnapshot(
                    nodeId: hn.nodeId, logicalNodeId: hn.nodeId, displayName: hn.displayName, tier: .tier0Local, gpuApi: "metal",
                    gpuName: hn.gpuSummary ?? "Apple Silicon Unified GPU (MPS / MLX)",
                    chipSpecSummary: [hn.cpuCores.map { "\($0)-Core Apple Silicon" }, "\(memGB) GB 统一内存"].compactMap { $0 }.joined(separator: " · "),
                    priority: hn.priority, host: hn.isLocal ? "127.0.0.1" : hn.nodeId, wakeable: hn.wakeCapable,
                    powerState: hn.liveState.isOnline ? .online : (hn.wakeCapable ? .sleeping : .offline),
                    vramUsedMiB: 0, vramTotalMiB: totalMiB, vramFreeMiB: totalMiB, cpuCores: hn.cpuCores, systemMemoryGB: memGB,
                    tierNote: hn.isLocal ? "本机常开控制面中枢与 MPS/MLX 零延迟交互兜底" : "按需便携 Apple Silicon 统一内存节点"
                ))
            }
        } else if !mergedNodes.contains(where: { $0.tier == .tier0Local }) {
            let totalMiB = localMemGB * 1024
            mergedNodes.insert(FleetGPUNodeSnapshot(
                nodeId: raw.controller, logicalNodeId: raw.controller, displayName: Host.current().localizedName ?? "本机 Apple Silicon 中枢",
                tier: .tier0Local, gpuApi: "metal", gpuName: "Apple Silicon Unified GPU (MPS / MLX)",
                chipSpecSummary: "\(localCores)-Core CPU · \(localMemGB) GB 统一内存", priority: 950, host: "127.0.0.1",
                wakeable: false, powerState: .online, vramUsedMiB: 0, vramTotalMiB: totalMiB, vramFreeMiB: totalMiB,
                cpuCores: localCores, systemMemoryGB: localMemGB, tierNote: "本机常开控制面中枢与 MPS/MLX 零延迟交互兜底"
            ), at: 0)
        }
        if !mergedNodes.contains(where: { $0.tier == .tier2HpcSlurm }) {
            let hpcOn = Self.isHPCBurstTierConfigured()
            mergedNodes.append(FleetGPUNodeSnapshot(
                nodeId: "tier2-hpc-slurm-adapter", logicalNodeId: "hpc-slurm", displayName: "HPC 科研集群批处理池 (Slurm)",
                tier: .tier2HpcSlurm, gpuApi: "cuda", gpuName: "Multi-GPU A100 / 3090 / 96 GB PPU Batch Pool",
                chipSpecSummary: hpcOn ? "Slurm 批处理池已配置 · 通过 opl-fleet run --tier hpc 按需调度" : "Thin Slurm Batch Adapter · >24 GB 大显存与长耗时离线批处理",
                priority: 300, host: "opl-fleet run --tier hpc", wakeable: false, powerState: hpcOn ? .online : .unconfigured,
                vramUsedMiB: 0, vramTotalMiB: 81_920, vramFreeMiB: 81_920, tierNote: "严守分层边界：预检空闲状态页 + BatchMode SSH sbatch 1-GPU 起步，禁常驻反向隧道"
            ))
        }
        if !mergedNodes.contains(where: { $0.tier == .tier3CloudColab }) {
            let colabOn = ["/opt/homebrew/bin/colab", "/usr/local/bin/colab", "\(FileManager.default.homeDirectoryForCurrentUser.path)/.local/bin/colab"].contains { FileManager.default.isExecutableFile(atPath: $0) }
            mergedNodes.append(FleetGPUNodeSnapshot(
                nodeId: "tier3-colab-burst-adapter", logicalNodeId: "colab-burst", displayName: "Google Colab 云端弹性突发",
                tier: .tier3CloudColab, gpuApi: "cuda", gpuName: "Ephemeral T4 / L4 / A100 / H100 Runtime",
                chipSpecSummary: colabOn ? "google-colab-cli 已就绪 · colab run 一次性会话" : "Thin Ephemeral Burst Adapter · 按需安装 google-colab-cli 启用",
                priority: 150, host: "opl-fleet run --tier colab", wakeable: false, powerState: colabOn ? .online : .unconfigured,
                vramUsedMiB: 0, vramTotalMiB: 40_960, vramFreeMiB: 40_960, tierNote: "跑完拉回产物即销毁会话，按 Compute Units 计费，严禁常驻化或用于私有/NSFW 流量"
            ))
        }
        result.nodes = mergedNodes
        return result
    }

    nonisolated internal static func isHPCBurstTierConfigured(env: [String: String] = ProcessInfo.processInfo.environment, registryDir: URL? = nil) -> Bool {
        if !(env["OPL_HPC_STATUS_URL"] ?? "").trimmingCharacters(in: .whitespacesAndNewlines).isEmpty && !(env["OPL_HPC_SSH_HOST"] ?? "").trimmingCharacters(in: .whitespacesAndNewlines).isEmpty { return true }
        guard let dir = registryDir ?? discoverFleetRegistryDir(),
              let data = try? Data(contentsOf: dir.appendingPathComponent("fleet.json")),
              let hpc = ((try? JSONSerialization.jsonObject(with: data)) as? [String: Any])?["burst_tiers"].flatMap({ $0 as? [String: Any] })?["hpc"] as? [String: Any],
              let u = hpc["status_url"] as? String, let h = hpc["ssh_host"] as? String else { return false }
        return !u.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty && !h.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
    }

    nonisolated private static func parseRuntimeBaseline(from healthData: Data?, currentSnapshot: FleetGPUSnapshotDocument?) -> FleetRuntimeBaselineSummary {
        var comfyVer = currentSnapshot?.nodes.flatMap(\.services).first { $0.serviceId == "comfy" && ($0.runtimeVersion?.isEmpty == false) }?.runtimeVersion ?? "等待探活"
        var torchVer = "动态读取", renderdVer = "动态读取", allAligned = true
        if let healthData, let obj = try? JSONSerialization.jsonObject(with: healthData) as? [String: Any] {
            if let a = obj["all_online_aligned"] as? Bool { allAligned = a }
            if let rv = (obj["authoritative_ref"] as? [String: Any])?["renderd_version"] as? String, !rv.isEmpty { renderdVer = rv }
            if let ai = obj["ai_runtime_summary"] as? [String: Any] {
                if let cv = (ai["comfyui_versions"] as? [String])?.first, !cv.isEmpty { comfyVer = cv }
                if let pv = (ai["pytorch_versions"] as? [String])?.first, !pv.isEmpty { torchVer = pv }
            }
        }
        return FleetRuntimeBaselineSummary(comfyUIVersion: comfyVer, pytorchVersion: torchVer, idleUnloadPluginSummary: "opl_idle_unload · 180s 自释就绪", immichBaselineSummary: "WORKERS=1 · TTL=120s · ARENA=false", renderdVersion: renderdVer, allOnlineAligned: allAligned)
    }

    nonisolated private static func parseModelAlignmentRows(syncCheckData: Data?, upstreamData: Data?, nodeDisplayNames: [String: String], runtimeBaseline: FleetRuntimeBaselineSummary) -> [FleetModelAlignmentRow] {
        var upstreamByModel: [String: (String?, Bool)] = [:]
        if let upstreamData, let obj = try? JSONSerialization.jsonObject(with: upstreamData) as? [String: Any],
           let items = (obj["models"] as? [[String: Any]]) ?? (obj["updates"] as? [[String: Any]]) {
            for item in items { if let ref = item["model_ref"] as? String { upstreamByModel[ref] = ((item["latest_version"] as? String) ?? (item["upstream_latest"] as? String), (item["update_available"] as? Bool) ?? false) } }
        }
        if let syncCheckData, let modelsArr = ((try? JSONSerialization.jsonObject(with: syncCheckData)) as? [String: Any])?["models"] as? [[String: Any]] {
            return modelsArr.compactMap { m in
                guard let ref = m["model_ref"] as? String else { return nil }
                let svc = (m["service_id"] as? String) ?? "comfy"
                let nsMap = (m["node_states"] as? [String: [String: Any]]) ?? [:]
                let details = nsMap.keys.sorted().compactMap { nid -> FleetModelNodeCheckDetail? in
                    guard let d = nsMap[nid] else { return nil }
                    let rawSt = ((d["status"] as? String) ?? "aligned").lowercased()
                    let miss = (d["missing_files"] as? [String]) ?? []
                    let mism = (d["mismatched_files"] as? [String]) ?? []
                    let dep = (d["deprecated_files"] as? [String]) ?? []
                    let st: FleetNodeModelAlignmentState
                    if !miss.isEmpty || !mism.isEmpty || rawSt == "drifted" || rawSt == "missing" {
                        st = .drifted
                    } else if !dep.isEmpty || rawSt == "prunable_legacy" {
                        st = .prunableLegacy
                    } else if rawSt == "sleeping" {
                        st = .sleepingPending
                    } else if rawSt == "offline" || rawSt == "unreachable" {
                        st = .unreachable
                    } else {
                        st = .aligned
                    }
                    return FleetModelNodeCheckDetail(nodeId: nid, nodeDisplayName: nodeDisplayNames[nid] ?? nid, status: st, missingFiles: miss, mismatchedFiles: mism, deprecatedFiles: dep)
                }
                let rt: String
                switch svc {
                case "comfy": rt = "ComfyUI \(runtimeBaseline.comfyUIVersion) · \(runtimeBaseline.pytorchVersion)"
                case "tts": rt = "opl-tts-cuda · 180s IdleTTL"
                case "rp-llm": rt = "llama.cpp / systemd · 切离即停"
                case "immich-ml": rt = "Immich ML · \(runtimeBaseline.immichBaselineSummary)"
                default: rt = svc
                }
                let up = upstreamByModel[ref]
                let lockedVersion = (m["version"] as? String) ?? ref.components(separatedBy: "@").last ?? "locked"
                let capabilities = (m["capabilities"] as? [String]) ?? []
                let targetGroups = (m["target_groups"] as? [String]) ?? []
                let fileCount = (m["file_count"] as? Int) ?? 1
                let totalBytes = (m["total_bytes"] as? Int64) ?? Int64((m["total_bytes"] as? Int) ?? 0)
                return FleetModelAlignmentRow(
                    modelRef: ref,
                    lockedVersion: lockedVersion,
                    serviceId: svc,
                    capabilities: capabilities,
                    targetGroups: targetGroups,
                    fileCount: fileCount,
                    totalBytes: totalBytes,
                    runtimeSummary: rt,
                    nodeStates: details,
                    upstreamRepo: m["upstream_repo"] as? String,
                    upstreamAvailableVersion: up?.0,
                    upstreamUpdateAvailable: up?.1 ?? false
                )
            }
        }
        guard let dir = discoverFleetRegistryDir(), let data = try? Data(contentsOf: dir.appendingPathComponent("models.lock.json")),
              let modelsMap = ((try? JSONSerialization.jsonObject(with: data)) as? [String: Any])?["models"] as? [String: [String: Any]] else { return [] }
        return modelsMap.keys.sorted().compactMap { key in
            guard let m = modelsMap[key] else { return nil }
            let files = (m["files"] as? [[String: Any]]) ?? []
            let lockedVersion = (m["version"] as? String) ?? "locked"
            let serviceId = (m["service_id"] as? String) ?? "comfy"
            let targetGroups = (m["target_groups"] as? [String]) ?? []
            let totalBytes: Int64 = files.reduce(0) { acc, entry in
                let size = (entry["bytes"] as? Int64) ?? Int64((entry["bytes"] as? Int) ?? 0)
                return acc + size
            }
            return FleetModelAlignmentRow(
                modelRef: key,
                lockedVersion: lockedVersion,
                serviceId: serviceId,
                capabilities: [],
                targetGroups: targetGroups,
                fileCount: files.count,
                totalBytes: totalBytes,
                runtimeSummary: "ComfyUI \(runtimeBaseline.comfyUIVersion)",
                nodeStates: [],
                upstreamRepo: m["upstream_repo"] as? String,
                upstreamAvailableVersion: nil,
                upstreamUpdateAvailable: false
            )
        }
    }

    nonisolated public static func orderedCapabilityIds(from map: [String: FleetCapabilitySpec]) -> [String] {
        let preferred = ["image.anime_nsfw", "image.realistic_nsfw", "image.edit_nsfw", "tts.zh", "llm.rp_local", "immich-ml", "photo.restore"]
        return preferred.filter { map[$0] != nil } + map.keys.filter { !preferred.contains($0) }.sorted()
    }

    nonisolated private static func defaultPort(for serviceId: String) -> Int {
        switch serviceId { case "comfy": return 28189; case "tts": return 18940; case "rp-llm": return 8080; case "immich-ml": return 3003; default: return 0 }
    }

    nonisolated private static func defaultCapabilitySpecs() -> [String: FleetCapabilitySpec] {
        let c = { (s: String, v: Int, t: [String], r: String, p: String) in FleetCapabilitySpec(serviceId: s, minVramGB: v, allowedTiers: t, defaultModelRef: r, paramsProfile: p, allowCloudFallback: false) }
        return [
            "image.anime_nsfw": c("comfy", 10, ["lan", "local"], "wai-illustrious-sdxl@v16-dmd2", "fast_dmd2_6step"),
            "image.realistic_nsfw": c("comfy", 12, ["lan", "local"], "chroma1-hd@v1", "chroma_realistic"),
            "image.edit_nsfw": c("comfy", 12, ["lan", "local"], "qwen-rapid-aio-nsfw@v23", "qwen_rapid_4step"),
            "tts.zh": c("tts", 6, ["lan", "local"], "breeze-tts-2@v3.0.0", "breeze_bf16_sdpa"),
            "llm.rp_local": c("rp-llm", 18, ["lan", "local"], "rp-local-27b@q4_k_m", "context_16k"),
            "immich-ml": c("immich-ml", 4, ["lan"], "immich-clip-buffalo_l", "ttl_120s_arena_off"),
            "photo.restore": c("comfy", 6, ["lan", "local"], "codeformer-ddcolor@v1", "restore_colorize"),
        ]
    }
}
#endif
