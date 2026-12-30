#if os(macOS)
import AppKit
import Darwin
import Foundation
import OPLMacMenuBarKit
import UserNotifications

// MARK: - Local File Bus & Fallback Gateway State Reader

public struct FleetBridgeBus: Sendable {
    public let baseDirectoryURL: URL
    public let gatewayFallbackStateURL: URL
    public let activeSlotTTLSeconds: TimeInterval

    public var slotsDirectoryURL: URL {
        baseDirectoryURL.appendingPathComponent("slots", isDirectory: true)
    }

    public var actionsDirectoryURL: URL {
        baseDirectoryURL.appendingPathComponent("actions", isDirectory: true)
    }

    public var preferencesFileURL: URL {
        baseDirectoryURL.appendingPathComponent("preferences.json", isDirectory: false)
    }

    public static func defaultBaseDirectoryURL(
        environment: [String: String] = ProcessInfo.processInfo.environment
    ) -> URL {
        if let override = environment["OPL_FLEET_BRIDGE_DIR"]?.trimmingCharacters(in: .whitespacesAndNewlines),
           !override.isEmpty {
            return URL(fileURLWithPath: (override as NSString).expandingTildeInPath, isDirectory: true)
        }
        let home = environment["HOME"] ?? NSHomeDirectory()
        return URL(fileURLWithPath: home, isDirectory: true)
            .appendingPathComponent(".local/state/opl-fleet/bridge", isDirectory: true)
    }

    public static func defaultGatewayFallbackURL(
        environment: [String: String] = ProcessInfo.processInfo.environment
    ) -> URL {
        if let override = environment["OPL_GATEWAY_STATE_PATH"]?.trimmingCharacters(in: .whitespacesAndNewlines),
           !override.isEmpty {
            return URL(fileURLWithPath: (override as NSString).expandingTildeInPath)
        }
        let homeURL = URL(fileURLWithPath: environment["HOME"] ?? NSHomeDirectory(), isDirectory: true)
        let canonical = OPLPaths.configDir(
            slug: "opl-fleet-bridge",
            homeDirectory: homeURL,
            environment: environment
        ).appendingPathComponent("gateway-state.json")
        if FileManager.default.fileExists(atPath: canonical.path) {
            return canonical
        }
        let legacy = homeURL.appendingPathComponent("Library/Application Support/CodexModelManager/gateway-state.json")
        if FileManager.default.fileExists(atPath: legacy.path) {
            return legacy
        }
        return canonical
    }

    public init(
        baseDirectoryURL: URL = FleetBridgeBus.defaultBaseDirectoryURL(),
        gatewayFallbackStateURL: URL = FleetBridgeBus.defaultGatewayFallbackURL(),
        activeSlotTTLSeconds: TimeInterval = 15.0
    ) {
        self.baseDirectoryURL = baseDirectoryURL
        self.gatewayFallbackStateURL = gatewayFallbackStateURL
        self.activeSlotTTLSeconds = activeSlotTTLSeconds
    }

    public static func isProcessAlive(_ pid: Int32) -> Bool {
        guard pid > 0 else { return false }
        if kill(pid, 0) == 0 { return true }
        return errno == EPERM
    }

    public static func maskEmail(_ email: String?) -> String? {
        guard let raw = email?.trimmingCharacters(in: .whitespacesAndNewlines), !raw.isEmpty else {
            return nil
        }
        let parts = raw.split(separator: "@", maxSplits: 1)
        guard parts.count == 2 else { return raw }
        let name = String(parts[0])
        let domain = String(parts[1])
        if name.count <= 2 {
            return "\(name.prefix(1))***@\(domain)"
        }
        return "\(name.prefix(2))***@\(domain)"
    }

    func ensurePrivateDirectory(_ dir: URL) throws {
        let fm = FileManager.default
        if !fm.fileExists(atPath: dir.path) {
            try fm.createDirectory(at: dir, withIntermediateDirectories: true, attributes: [.posixPermissions: 0o700])
        }
        try? fm.setAttributes([.posixPermissions: 0o700], ofItemAtPath: dir.path)
    }

    public func publishSlot(_ envelope: FleetBridgeSlotEnvelope) throws {
        try ensurePrivateDirectory(baseDirectoryURL)
        try ensurePrivateDirectory(slotsDirectoryURL)
        let targetURL = slotsDirectoryURL.appendingPathComponent("\(envelope.slotId.rawValue).json")
        let tempURL = slotsDirectoryURL.appendingPathComponent(".\(envelope.slotId.rawValue).tmp.\(UUID().uuidString)")
        let encoder = JSONEncoder()
        encoder.outputFormatting = [.sortedKeys]
        encoder.dateEncodingStrategy = .iso8601
        let data = try encoder.encode(envelope)
        try data.write(to: tempURL)
        try? FileManager.default.setAttributes([.posixPermissions: 0o600], ofItemAtPath: tempURL.path)
        if FileManager.default.fileExists(atPath: targetURL.path) {
            _ = try FileManager.default.replaceItemAt(targetURL, withItemAt: tempURL)
        } else {
            try FileManager.default.moveItem(at: tempURL, to: targetURL)
        }
        try? FileManager.default.setAttributes([.posixPermissions: 0o600], ofItemAtPath: targetURL.path)
    }

    public func removeSlot(_ slotId: FleetBridgeSlotID) {
        let targetURL = slotsDirectoryURL.appendingPathComponent("\(slotId.rawValue).json")
        try? FileManager.default.removeItem(at: targetURL)
    }

    public func readPreferences(
        environment: [String: String] = ProcessInfo.processInfo.environment,
        fileManager: FileManager = .default
    ) -> FleetBridgePreferences {
        let decoder = JSONDecoder()
        decoder.dateDecodingStrategy = .iso8601
        do {
            let data = try Data(contentsOf: preferencesFileURL)
            return try decoder.decode(FleetBridgePreferences.self, from: data)
        } catch let error as CocoaError where error.code == .fileReadNoSuchFile {
            let home = URL(fileURLWithPath: environment["HOME"] ?? NSHomeDirectory(), isDirectory: true)
            return FleetBridgePreferences(enabledPlugins: FleetBridgePreferences.defaultEnabledPlugins(
                homeDirectory: home, environment: environment, fileManager: fileManager
            ))
        } catch {
            return FleetBridgePreferences()
        }
    }

    public func writePreferences(_ prefs: FleetBridgePreferences) throws {
        try ensurePrivateDirectory(baseDirectoryURL)
        let tempURL = baseDirectoryURL.appendingPathComponent(".preferences.tmp.\(UUID().uuidString)")
        let encoder = JSONEncoder()
        encoder.outputFormatting = [.sortedKeys]
        encoder.dateEncodingStrategy = .iso8601
        var updated = prefs
        updated.updatedAt = Date()
        let data = try encoder.encode(updated)
        try data.write(to: tempURL)
        try? FileManager.default.setAttributes([.posixPermissions: 0o600], ofItemAtPath: tempURL.path)
        if FileManager.default.fileExists(atPath: preferencesFileURL.path) {
            _ = try FileManager.default.replaceItemAt(preferencesFileURL, withItemAt: tempURL)
        } else {
            try FileManager.default.moveItem(at: tempURL, to: preferencesFileURL)
        }
        try? FileManager.default.setAttributes([.posixPermissions: 0o600], ofItemAtPath: preferencesFileURL.path)
    }

    public func readActiveSlots(
        now: Date = Date(),
        pidChecker: (Int32) -> Bool = FleetBridgeBus.isProcessAlive
    ) -> [FleetBridgeSlotID: FleetBridgeSlotEnvelope] {
        let decoder = JSONDecoder()
        decoder.dateDecodingStrategy = .iso8601
        var result: [FleetBridgeSlotID: FleetBridgeSlotEnvelope] = [:]

        for slotId in FleetBridgeSlotID.allCases {
            let url = slotsDirectoryURL.appendingPathComponent("\(slotId.rawValue).json")
            guard let data = try? Data(contentsOf: url),
                  let env = try? decoder.decode(FleetBridgeSlotEnvelope.self, from: data),
                  env.schema == FleetBridgeSchema.slotEnvelope else {
                continue
            }
            if slotId == .gateway {
                // Gateway is a passive configuration & balance cache slot (`canLead == false`);
                // keep it readable even after the configurator window closes.
                result[slotId] = env
                continue
            }
            let age = now.timeIntervalSince(env.updatedAt)
            if age <= activeSlotTTLSeconds && pidChecker(env.pid) {
                var resolved = env
                if slotId == .host,
                   baseDirectoryURL.standardizedFileURL.path == Self.defaultBaseDirectoryURL().standardizedFileURL.path,
                   let host = resolved.host {
                    resolved.host = Self.enrichHostPayloadFromLocalCache(host)
                }
                result[slotId] = resolved
            }
        }

        if result[.gateway] == nil, let fallbackGateway = readFallbackGatewayPayload() {
            result[.gateway] = FleetBridgeSlotEnvelope(
                slotId: .gateway,
                pid: 0,
                priority: FleetBridgeSlotID.gateway.defaultPriority,
                canLead: false,
                appName: "OPL Gateway Companion",
                bundlePath: nil,
                updatedAt: fallbackGateway.snapshotUpdatedAt ?? now,
                gateway: fallbackGateway
            )
        }

        if result[.host] == nil,
           baseDirectoryURL.standardizedFileURL.path == Self.defaultBaseDirectoryURL().standardizedFileURL.path,
           let fallbackHost = Self.readFallbackHostPayload(pidChecker: pidChecker)
        {
            result[.host] = FleetBridgeSlotEnvelope(
                slotId: .host,
                pid: 0,
                priority: FleetBridgeSlotID.host.defaultPriority,
                canLead: false,
                appName: "OPL Fleet Host",
                bundlePath: nil,
                updatedAt: now,
                host: fallbackHost
            )
        }

        return result
    }

    private struct LocalCachedHardwareBrief: Decodable {
        let cpu_cores: Int?
        let memory_gb: Int?
        let gpu_summary: String?
        let cpu_model: String?
    }

    private struct LocalCachedHardwareFile: Decodable {
        let nodes: [String: LocalCachedHardwareBrief]?
    }

    private struct LocalFleetNodeSchedulingEntry: Decodable {
        let max_slots: Int?
        let exclusive_tags: [String]?
    }

    private struct LocalFleetNodeRegistryEntry: Decodable {
        let labels: [String]?
        let max_slots: Int?
        let exclusive_tags: [String]?
        let scheduling: LocalFleetNodeSchedulingEntry?
    }

    private struct LocalFleetNodesRegistryFile: Decodable {
        let nodes: [String: LocalFleetNodeRegistryEntry]?
    }

    private struct LocalInstancePointerFile: Decodable {
        let path: String?
    }

    private static func enrichHostPayloadFromLocalCache(_ host: FleetHostSlotPayload) -> FleetHostSlotPayload {
        let needsEnrichment = host.nodes.contains(where: {
            $0.cpuCores == nil || $0.memoryGb == nil || $0.labels.isEmpty || host.nodeSlotStatuses[$0.nodeId] == nil
        })
        guard needsEnrichment else {
            return host
        }
        let env = ProcessInfo.processInfo.environment
        let home = env["HOME"] ?? NSHomeDirectory()
        let hwURL = URL(fileURLWithPath: home, isDirectory: true)
            .appendingPathComponent(".local/state/opl-flow/fleet/assets_hardware_cache.json")
        let pointerPathRaw = env["OPL_FLEET_INSTANCE_POINTER"]
            ?? env["OPL_FLOW_INSTANCE_POINTER"]
            ?? URL(fileURLWithPath: home, isDirectory: true)
                .appendingPathComponent(".config/opl-flow/instance.json")
                .path
        let pointerExpanded = pointerPathRaw.hasPrefix("~/")
            ? home + "/" + pointerPathRaw.dropFirst(2)
            : pointerPathRaw
        let pointerURL = URL(fileURLWithPath: pointerExpanded)
        let resolvedInstanceDir: String? = (try? Data(contentsOf: pointerURL))
            .flatMap { try? JSONDecoder().decode(LocalInstancePointerFile.self, from: $0).path }
            .map { raw in
                raw.hasPrefix("~/") ? home + "/" + raw.dropFirst(2) : raw
            }
        let regURL = resolvedInstanceDir
            .map { URL(fileURLWithPath: $0, isDirectory: true).appendingPathComponent("fleet/nodes.json") }

        let hwMap: [String: LocalCachedHardwareBrief] = (try? Data(contentsOf: hwURL))
            .flatMap { try? JSONDecoder().decode(LocalCachedHardwareFile.self, from: $0).nodes } ?? [:]
        let regMap: [String: LocalFleetNodeRegistryEntry] = regURL
            .flatMap { try? Data(contentsOf: $0) }
            .flatMap { try? JSONDecoder().decode(LocalFleetNodesRegistryFile.self, from: $0).nodes } ?? [:]

        guard !hwMap.isEmpty || !regMap.isEmpty else { return host }
        var copy = host
        copy.nodes = host.nodes.map { node in
            var item = node
            if let hw = hwMap[node.nodeId] {
                if item.cpuCores == nil { item.cpuCores = hw.cpu_cores }
                if item.memoryGb == nil { item.memoryGb = hw.memory_gb }
                if item.gpuSummary == nil { item.gpuSummary = hw.gpu_summary }
                if item.cpuModel == nil { item.cpuModel = hw.cpu_model }
            }
            if let reg = regMap[node.nodeId] {
                if item.labels.isEmpty, let labels = reg.labels, !labels.isEmpty {
                    item.labels = labels
                }
                if copy.nodeSlotStatuses[node.nodeId] == nil {
                    let regMax = reg.scheduling?.max_slots ?? reg.max_slots ?? 1
                    let regTags = reg.scheduling?.exclusive_tags ?? reg.exclusive_tags ?? []
                    let hasOwner = !(node.activeLeaseOwner ?? "").isEmpty || node.liveState == .leased
                    copy.nodeSlotStatuses[node.nodeId] = FleetNodeSlotStatus(
                        maxSlots: max(1, regMax),
                        usedSlots: hasOwner ? 1 : 0,
                        exclusiveNodeHeld: hasOwner && regMax <= 1,
                        heldExclusiveTags: [],
                        configuredExclusiveTags: regTags,
                        activeLeaseCount: hasOwner ? 1 : 0
                    )
                }
            }
            return item
        }
        return copy
    }

    private struct LocalHostDaemonMetaFile: Decodable {
        let pid: Int32?
        let version: String?
    }

    private struct LocalHostBridgeNodeFile: Decodable {
        let node_id: String
        let display_name: String
        let site: String?
        let network_tier: String?
        let live_state: String
        let hardware_summary: String?
        let labels: [String]?
        let cpu_cores: Int?
        let memory_gb: Int?
        let gpu_summary: String?
        let cpu_model: String?
        let active_lease_owner: String?
        let max_slots: Int?
        let used_slots: Int?
        let available_slots: Int?
        let exclusive_node_held: Bool?
        let held_exclusive_tags: [String]?
        let exclusive_tags: [String]?
        let active_lease_count: Int?
        let wake_capable: Bool?
        let sleep_capable: Bool?
        let is_local: Bool?
        let priority: Int?
    }

    private struct LocalHostBridgeQueuedJobFile: Decodable {
        let queue_id: String
        let kind: String?
        let target_host: String?
        let priority: Int?
        let slots: Int?
        let exclusive_node: Bool?
        let exclusive_tags: [String]?
        let state: String?
        let wait_reason: String?
        let summary: String?
        let origin_carrier: String?
        let origin_context: String?
        let position: Int?
        let created_at: String?
        let expires_at: String?
    }

    private struct LocalHostBridgeDispatchFile: Decodable {
        let run_id: String
        let origin_node: String?
        let origin_carrier: String?
        let origin_context: String?
        let executed_on: String
        let route_channel: String?
        let command_summary: String
        let status: String
        let started_at: String
        let finished_at: String?
        let duration_ms: Int?
        let exit_code: Int?
        let woken: Bool?
        let fallback: Bool?
        let timeout_reason: String?
        let failure_excerpt: String?
        let promoted_job_id: String?
    }

    private struct LocalHostFlowAttentionFile: Decodable {
        let needs_action_count: Int?
        let blocked_count: Int?
    }

    private struct LocalHostBridgeDTOFile: Decodable {
        let remote_running_jobs: Int?
        let remote_queued_jobs: Int?
        let queued_jobs: [LocalHostBridgeQueuedJobFile]?
        let nodes: [LocalHostBridgeNodeFile]?
        let recent_dispatches: [LocalHostBridgeDispatchFile]?
        let flow_attention: LocalHostFlowAttentionFile?
    }

    /// Pre-warms `.host` directly from local daemon state (`daemon.json` + `fleet-bridge-host.json`)
    /// when the daemon PID is already alive, eliminating cold-start waiting spinners on Tab 3.
    public static func readFallbackHostPayload(
        stateDir: String? = nil,
        pidChecker: (Int32) -> Bool = FleetBridgeBus.isProcessAlive
    ) -> FleetHostSlotPayload? {
        let env = ProcessInfo.processInfo.environment
        let home = env["HOME"] ?? NSHomeDirectory()
        let candidates: [String]
        if let stateDir, !stateDir.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty {
            candidates = [stateDir]
        } else {
            let primary = env["OPL_BRIDGE_STATE_DIR"] ?? "/tmp/opl-gemini-companion"
            let persistent = URL(fileURLWithPath: home, isDirectory: true)
                .appendingPathComponent(".local/state/opl-fleet/host")
                .path
            candidates = primary == persistent ? [primary] : [primary, persistent]
        }

        for dir in candidates {
            let daemonURL = URL(fileURLWithPath: dir, isDirectory: true).appendingPathComponent("daemon.json")
            guard let daemonData = try? Data(contentsOf: daemonURL),
                  let meta = try? JSONDecoder().decode(LocalHostDaemonMetaFile.self, from: daemonData),
                  let daemonPid = meta.pid,
                  daemonPid > 0,
                  pidChecker(daemonPid)
            else {
                continue
            }

            let dtoURL = URL(fileURLWithPath: dir, isDirectory: true).appendingPathComponent("fleet-bridge-host.json")
            let dto = (try? Data(contentsOf: dtoURL))
                .flatMap { try? JSONDecoder().decode(LocalHostBridgeDTOFile.self, from: $0) }

            var slotStatuses: [String: FleetNodeSlotStatus] = [:]
            let nodes: [FleetBridgeNodeItem] = (dto?.nodes ?? []).map { item in
                if item.max_slots != nil || item.used_slots != nil || !(item.held_exclusive_tags ?? []).isEmpty || !(item.exclusive_tags ?? []).isEmpty {
                    let maxS = max(1, item.max_slots ?? 1)
                    let usedS = max(0, item.used_slots ?? (item.active_lease_owner != nil ? 1 : 0))
                    slotStatuses[item.node_id] = FleetNodeSlotStatus(
                        maxSlots: maxS,
                        usedSlots: usedS,
                        availableSlots: item.available_slots,
                        exclusiveNodeHeld: item.exclusive_node_held ?? false,
                        heldExclusiveTags: item.held_exclusive_tags ?? [],
                        configuredExclusiveTags: item.exclusive_tags ?? [],
                        activeLeaseCount: item.active_lease_count ?? (usedS > 0 ? 1 : 0)
                    )
                }
                return FleetBridgeNodeItem(
                    nodeId: item.node_id,
                    displayName: item.display_name,
                    site: item.site,
                    networkTier: item.network_tier,
                    liveState: FleetNodeLiveState(rawValue: item.live_state) ?? .offline,
                    hardwareSummary: item.hardware_summary,
                    labels: item.labels ?? [],
                    cpuCores: item.cpu_cores,
                    memoryGb: item.memory_gb,
                    gpuSummary: item.gpu_summary,
                    cpuModel: item.cpu_model,
                    activeLeaseOwner: item.active_lease_owner,
                    wakeCapable: item.wake_capable ?? false,
                    sleepCapable: item.sleep_capable ?? false,
                    isLocal: item.is_local ?? false,
                    priority: item.priority ?? 500
                )
            }

            let queuedItems: [FleetQueuedJobItem] = (dto?.queued_jobs ?? []).map { q in
                FleetQueuedJobItem(
                    queueId: q.queue_id,
                    kind: q.kind ?? "remote_job_start",
                    targetHost: q.target_host ?? "auto",
                    priority: q.priority ?? 300,
                    slots: q.slots ?? 1,
                    exclusiveNode: q.exclusive_node ?? false,
                    exclusiveTags: q.exclusive_tags ?? [],
                    state: q.state ?? "queued",
                    waitReason: q.wait_reason,
                    summary: q.summary ?? q.queue_id,
                    originCarrier: q.origin_carrier,
                    originContext: q.origin_context,
                    position: q.position,
                    createdAt: q.created_at ?? "",
                    expiresAt: q.expires_at ?? ""
                )
            }

            let dispatches: [FleetBridgeDispatchItem] = (dto?.recent_dispatches ?? []).map { d in
                FleetBridgeDispatchItem(
                    runId: d.run_id,
                    originNode: d.origin_node,
                    originCarrier: d.origin_carrier,
                    originContext: d.origin_context,
                    executedOn: d.executed_on,
                    routeChannel: d.route_channel,
                    commandSummary: d.command_summary,
                    status: FleetDispatchStatus(rawValue: d.status) ?? .unknown,
                    startedAt: d.started_at,
                    finishedAt: d.finished_at,
                    durationMs: d.duration_ms,
                    exitCode: d.exit_code,
                    woken: d.woken ?? false,
                    fallback: d.fallback ?? false,
                    timeoutReason: d.timeout_reason.flatMap(FleetTimeoutReason.init(rawValue:)),
                    failureExcerpt: d.failure_excerpt,
                    promotedJobId: d.promoted_job_id
                )
            }

            let basePayload = FleetHostSlotPayload(
                daemonAlive: true,
                daemonVersion: meta.version,
                fdaGranted: stateDir != nil || FleetBridgeRuntime.hasFullDiskAccess(),
                localRunningJobs: 0,
                remoteRunningJobs: dto?.remote_running_jobs ?? 0,
                remoteQueuedJobs: max(dto?.remote_queued_jobs ?? 0, queuedItems.count),
                nodes: nodes,
                nodeSlotStatuses: slotStatuses,
                queuedJobs: queuedItems,
                recentDispatches: dispatches,
                flowNeedsActionCount: dto?.flow_attention?.needs_action_count ?? 0,
                flowBlockedCount: dto?.flow_attention?.blocked_count ?? 0,
                lastError: nil
            )
            return enrichHostPayloadFromLocalCache(basePayload)
        }

        return nil
    }

    /// Reads sanitized `gateway-state.json` directly from disk when `OPL Gateway Companion` is not running,
    /// ensuring API-key balance & group quota linkage works with zero background process overhead.
    public func readFallbackGatewayPayload() -> FleetGatewaySlotPayload? {
        guard FileManager.default.fileExists(atPath: gatewayFallbackStateURL.path),
              let data = try? Data(contentsOf: gatewayFallbackStateURL),
              let root = (try? JSONSerialization.jsonObject(with: data)) as? [String: Any] else {
            return nil
        }

        let account = root["account"] as? [String: Any]
        let profile = account?["profile"] as? [String: Any]
        let usage = account?["usage"] as? [String: Any]
        let email = profile?["email"] as? String
        let balance = profile?["balanceAmount"] as? Double
        let currency = (profile?["balanceCurrency"] as? String) ?? (usage?["currency"] as? String) ?? "USD"
        let todayCost = usage?["todayCost"] as? Double
        let todayTokens = (usage?["todayTokens"] as? NSNumber)?.int64Value
        let updatedAtStr = account?["updatedAt"] as? String
        let updatedAt = updatedAtStr.flatMap { ISO8601DateFormatter().date(from: $0) }

        var groupQuotas: [GatewayGroupQuotaItem] = []
        if let managedKeys = root["managedGroupKeys"] as? [String: Any] {
            for (slug, rawMeta) in managedKeys.sorted(by: { $0.key < $1.key }) {
                guard let meta = rawMeta as? [String: Any] else { continue }
                let status = (meta["status"] as? String) ?? "active"
                let maskedKey = (meta["maskedKey"] as? String) ?? "sk-***"
                let name = (meta["name"] as? String) ?? slug
                let preserved = meta["preservedAttributes"] as? [String: Any]
                let unlimited = (preserved?["unlimited_quota"] as? Bool)
                    ?? (preserved?["unlimitedQuota"] as? Bool)
                    ?? (preserved?["remain_quota"] == nil && preserved?["quota"] == nil)
                let remainRaw = (preserved?["remain_quota"] as? NSNumber)?.doubleValue
                    ?? (preserved?["remainQuota"] as? NSNumber)?.doubleValue
                let usedRaw = (preserved?["used_quota"] as? NSNumber)?.doubleValue
                    ?? (preserved?["usedQuota"] as? NSNumber)?.doubleValue
                // NewAPI/OneAPI stores quota in 1/500000 USD units when > 10000, or direct USD when decimal.
                let normalizeQuota: (Double?) -> Double? = { val in
                    guard let val, val >= 0 else { return nil }
                    return val > 10_000 ? (val / 500_000.0) : val
                }
                groupQuotas.append(
                    GatewayGroupQuotaItem(
                        groupSlug: slug,
                        displayName: name,
                        status: status,
                        maskedKey: maskedKey,
                        remainingQuotaUSD: unlimited ? nil : normalizeQuota(remainRaw),
                        usedQuotaUSD: normalizeQuota(usedRaw),
                        unlimited: unlimited
                    )
                )
            }
        }

        let pendingDiffs = (root["pendingModelChanges"] as? [Any])?.count ?? 0
        var routingModes: [String: String] = [:]
        if let prefs = root["agentPreferences"] as? [String: Any] {
            for (target, rawPref) in prefs {
                guard let pref = rawPref as? [String: Any] else { continue }
                let enabled = (pref["enabled"] as? Bool) ?? true
                if enabled && pref["lastAppliedAt"] != nil {
                    routingModes[target] = "gateway_active"
                }
            }
        }

        let signedIn = account != nil || !groupQuotas.isEmpty
        guard signedIn || !routingModes.isEmpty else { return nil }

        return FleetGatewaySlotPayload(
            signedIn: signedIn,
            accountEmail: email,
            accountEmailMasked: Self.maskEmail(email),
            balanceAmount: balance,
            balanceCurrency: currency,
            todayCost: todayCost,
            todayTokens: todayTokens,
            groupQuotas: groupQuotas,
            agentRoutingModes: routingModes,
            pendingModelDiffCount: pendingDiffs,
            snapshotUpdatedAt: updatedAt
        )
    }

}

// MARK: - Deterministic Single-Icon Election & Strip Summary

/// Observes the directories because bus writers replace JSON files atomically.
@MainActor
public final class FleetBridgeDirectoryWatcher {
    private var sources: [DispatchSourceFileSystemObject] = []
    private var pending: DispatchWorkItem?
    private let onChange: @MainActor () -> Void

    public init(bus: FleetBridgeBus = FleetBridgeBus(), onChange: @escaping @MainActor () -> Void) {
        self.onChange = onChange
        for directory in [bus.baseDirectoryURL, bus.slotsDirectoryURL, bus.actionsDirectoryURL] {
            try? bus.ensurePrivateDirectory(directory)
            let descriptor = open(directory.path, O_EVTONLY | O_CLOEXEC)
            guard descriptor >= 0 else { continue }
            let source = DispatchSource.makeFileSystemObjectSource(
                fileDescriptor: descriptor,
                eventMask: [.write, .rename, .delete],
                queue: .main
            )
            source.setCancelHandler { close(descriptor) }
            source.setEventHandler { [weak self] in
                MainActor.assumeIsolated { self?.scheduleChange() }
            }
            sources.append(source)
            source.resume()
        }
    }

    private func scheduleChange() {
        guard !sources.isEmpty else { return }
        pending?.cancel()
        let work = DispatchWorkItem { [weak self] in
            MainActor.assumeIsolated {
                self?.pending = nil
                self?.onChange()
            }
        }
        pending = work
        DispatchQueue.main.asyncAfter(deadline: .now() + .milliseconds(45), execute: work)
    }

    public func stop() {
        pending?.cancel()
        pending = nil
        sources.forEach { $0.cancel() }
        sources.removeAll()
    }

    deinit {
        pending?.cancel()
        sources.forEach { $0.cancel() }
    }
}

public struct FleetBridgeState: Equatable, Sendable {
    public let selfSlot: FleetBridgeSlotID
    public let cooperationEnabled: Bool
    public let enabledPlugins: Set<FleetBridgePluginID>
    public let stripMode: FleetBridgeStripMode
    public let keepAwakeMode: FleetBridgeKeepAwakeMode
    public let leaderSlot: FleetBridgeSlotID
    public let shouldShowStatusItem: Bool
    public let isUnifiedBridgeMode: Bool
    public let availableTabs: [FleetBridgeTab]
    public let hostPayload: FleetHostSlotPayload?
    public let agentPayload: FleetAgentSlotPayload?
    public let linkPayload: FleetLinkSlotPayload?
    public let gatewayPayload: FleetGatewaySlotPayload?
    public let servicePlugins: [ServicePluginRuntimeStatus]
    public let stripText: String
    public let statusSymbolName: String
    public let hasAttentionWarning: Bool
    public let onboardingDismissed: Bool
}

public enum FleetBridgeElection {
    public static let cooperationDefaultsKey = "OPLFleetBridgeSingleIconCooperation"
    public static let stripModeDefaultsKey = "OPLFleetBridgeStripMode"

    /// Only yield the embedded host helper when a standalone legacy host app is active
    /// or a distinct external live host process already owns `.host`. Never yield to our
    /// own managed helper child or to a synthetic disk fallback slot (`pid == 0`).
    public static func shouldYieldHostPlugin(
        legacyHostRunning: Bool,
        activeHostSlot: FleetBridgeSlotEnvelope?,
        managedHostPid: Int32?,
        pidChecker: (Int32) -> Bool = FleetBridgeBus.isProcessAlive
    ) -> Bool {
        if legacyHostRunning { return true }
        guard let slot = activeHostSlot,
              slot.host?.daemonAlive == true,
              slot.pid > 0,
              slot.pid != managedHostPid else {
            return false
        }
        return pidChecker(slot.pid)
    }

    public static func compactThroughputText(_ tps: Double?) -> String {
        guard let tps else { return "-- t/s" }
        if tps >= 1_000 {
            return String(format: "%.1fk t/s", tps / 1_000.0)
        }
        if tps >= 10 {
            return String(format: "%.0f t/s", tps)
        }
        if tps > 0.05 {
            return String(format: "%.1f t/s", tps)
        }
        return "0 t/s"
    }

    public static func evaluate(
        selfSlot: FleetBridgeSlotID,
        preferences: FleetBridgePreferences,
        slots: [FleetBridgeSlotID: FleetBridgeSlotEnvelope],
        servicePlugins: [ServicePluginRuntimeStatus] = []
    ) -> FleetBridgeState {
        evaluate(selfSlot: selfSlot, cooperationEnabled: preferences.cooperationEnabled,
                 stripMode: preferences.stripMode, slots: slots, enabledPlugins: preferences.enabledPlugins,
                 servicePlugins: servicePlugins, onboardingDismissed: preferences.onboardingDismissed,
                 keepAwakeMode: preferences.keepAwakeMode)
    }

    public static func evaluate(
        selfSlot: FleetBridgeSlotID,
        cooperationEnabled: Bool = true,
        stripMode: FleetBridgeStripMode = .throughput,
        slots: [FleetBridgeSlotID: FleetBridgeSlotEnvelope],
        enabledPlugins: Set<FleetBridgePluginID> = Set(FleetBridgePluginID.allCases),
        servicePlugins: [ServicePluginRuntimeStatus] = [],
        onboardingDismissed: Bool = false,
        keepAwakeMode: FleetBridgeKeepAwakeMode = .onDemand
    ) -> FleetBridgeState {
        let leadCandidates = slots.values
            .filter { $0.canLead }
            .sorted { a, b in
                if a.priority != b.priority { return a.priority > b.priority }
                return a.slotId.rawValue < b.slotId.rawValue
            }

        let isBridge = selfSlot == .bridge
        let leaderSlot = isBridge ? .bridge : (leadCandidates.first?.slotId ?? selfSlot)
        let shouldShowStatusItem: Bool
        if leaderSlot == .bridge {
            shouldShowStatusItem = isBridge
        } else if selfSlot == .gateway {
            shouldShowStatusItem = !cooperationEnabled
        } else if !cooperationEnabled {
            shouldShowStatusItem = true
        } else {
            shouldShowStatusItem = (leaderSlot == selfSlot)
        }

        let host = !isBridge || enabledPlugins.contains(.fleetHost) ? slots[.host]?.host : nil
        let agent = !isBridge || enabledPlugins.contains(.pulseFuel) ? slots[.agent]?.agent : nil
        let link = !isBridge || enabledPlugins.contains(.fleetLink) ? slots[.link]?.link : nil
        let gateway = !isBridge || enabledPlugins.contains(.gateway) ? slots[.gateway]?.gateway : nil

        var detectedTabs: [FleetBridgeTab] = []
        if isBridge {
            if enabledPlugins.contains(.pulseFuel) || enabledPlugins.contains(.gateway) { detectedTabs.append(.fuel) }
            if enabledPlugins.contains(.fleetLink) { detectedTabs.append(.link) }
            if enabledPlugins.contains(.fleetHost) { detectedTabs.append(.fleet) }
            if !servicePlugins.isEmpty { detectedTabs.append(.services) }
        } else {
            if agent != nil || gateway != nil { detectedTabs.append(.fuel) }
            if link != nil { detectedTabs.append(.link) }
            if host != nil { detectedTabs.append(.fleet) }
        }
        if detectedTabs.isEmpty {
            switch selfSlot {
            case .bridge: break
            case .agent, .gateway: detectedTabs = [.fuel]
            case .link: detectedTabs = [.link]
            case .host: detectedTabs = [.fleet]
            }
        }

        let isUnified = isBridge || (cooperationEnabled && (detectedTabs.count >= 2 || selfSlot == .host))
        let tabs: [FleetBridgeTab] = isUnified && !isBridge ? [.fuel, .link, .fleet] : detectedTabs
        let strip = buildStripSummary(
            selfSlot: selfSlot,
            isUnified: isUnified,
            stripMode: stripMode,
            host: host,
            agent: agent,
            link: link,
            gateway: gateway
        )

        let hasServiceWarning = servicePlugins.contains { $0.enabled && $0.state.isAttention }
        let hasWarning = (host?.daemonAlive == false) || (host?.fdaGranted == false)
            || ((host?.flowNeedsActionCount ?? 0) > 0)
            || ((host?.flowBlockedCount ?? 0) > 0)
            || hasServiceWarning

        let symbol: String
        if let host, !host.daemonAlive {
            symbol = "bolt.trianglebadge.exclamationmark"
        } else if isUnified {
            symbol = "waveform.path.ecg"
        } else {
            switch selfSlot {
            case .host: symbol = "point.3.connected.trianglepath.dotted"
            case .bridge, .agent, .gateway: symbol = "waveform.path.ecg"
            case .link: symbol = "link"
            }
        }

        return FleetBridgeState(
            selfSlot: selfSlot,
            cooperationEnabled: cooperationEnabled,
            enabledPlugins: enabledPlugins,
            stripMode: stripMode,
            keepAwakeMode: keepAwakeMode,
            leaderSlot: leaderSlot,
            shouldShowStatusItem: shouldShowStatusItem,
            isUnifiedBridgeMode: isUnified,
            availableTabs: tabs,
            hostPayload: host,
            agentPayload: agent,
            linkPayload: link,
            gatewayPayload: gateway,
            servicePlugins: isBridge ? servicePlugins : [],
            stripText: strip,
            statusSymbolName: symbol,
            hasAttentionWarning: hasWarning,
            onboardingDismissed: onboardingDismissed
        )
    }

    public static func buildStripSummary(
        selfSlot: FleetBridgeSlotID,
        isUnified: Bool,
        stripMode: FleetBridgeStripMode = .throughput,
        host: FleetHostSlotPayload?,
        agent: FleetAgentSlotPayload?,
        link: FleetLinkSlotPayload?,
        gateway: FleetGatewaySlotPayload?
    ) -> String {
        if stripMode == .iconOnly {
            return ""
        }

        let tpsText = compactThroughputText(agent?.tokensPerSecond)
        let activeTasks = host?.totalActiveTasks ?? 0
        let queuedTasks = host?.effectiveQueuedJobsCount ?? 0

        let fuelBadge: String? = {
            if let primaryProvider = agent?.providers.first {
                switch primaryProvider.billingMode {
                case .oplGatewayAPIKey:
                    return gateway?.formattedBalance
                case .officialSubscription:
                    if let win = primaryProvider.primaryWindow {
                        return "\(Int(round(win.remainingPercent)))%"
                    }
                case .customAPIKey, .unconfigured:
                    break
                }
            }
            return gateway?.formattedBalance
        }()

        if !isUnified {
            switch selfSlot {
            case .bridge, .agent:
                return tpsText
            case .host:
                var hostParts: [String] = []
                if let host, !host.nodes.isEmpty {
                    hostParts.append("\(host.onlineNodeCount)/\(host.nodes.count)")
                }
                if activeTasks > 0 {
                    hostParts.append("↻\(activeTasks)")
                }
                if queuedTasks > 0 {
                    hostParts.append("⏳\(queuedTasks)")
                }
                return hostParts.joined(separator: " · ")
            case .link:
                if let link, link.oplAppRunningCount > 0 {
                    return "↻\(link.oplAppRunningCount)"
                }
                return ""
            case .gateway:
                return gateway?.formattedBalance ?? ""
            }
        }

        switch stripMode {
        case .throughput:
            if activeTasks > 0 && queuedTasks > 0 {
                return "\(tpsText) · ↻\(activeTasks) ⏳\(queuedTasks)"
            }
            if activeTasks > 0 {
                return "\(tpsText) · ↻\(activeTasks)"
            }
            if queuedTasks > 0 {
                return "\(tpsText) · ⏳\(queuedTasks)"
            }
            return tpsText
        case .throughputAndFleet:
            var parts = [tpsText]
            if let host, !host.nodes.isEmpty {
                parts.append("\(host.onlineNodeCount)/\(host.nodes.count)")
            }
            if activeTasks > 0 {
                parts.append("↻\(activeTasks)")
            }
            if queuedTasks > 0 {
                parts.append("⏳\(queuedTasks)")
            }
            return parts.joined(separator: " · ")
        case .fuelAndThroughput:
            var parts: [String] = []
            if let fuelBadge { parts.append(fuelBadge) }
            parts.append(tpsText)
            return parts.joined(separator: " · ")
        case .fleetSummary:
            var parts: [String] = []
            if let host, !host.nodes.isEmpty {
                parts.append("\(host.onlineNodeCount)/\(host.nodes.count)")
            }
            if activeTasks > 0 {
                parts.append("↻\(activeTasks)")
            }
            if queuedTasks > 0 {
                parts.append("⏳\(queuedTasks)")
            }
            return parts.joined(separator: " · ")
        case .iconOnly:
            return ""
        }
    }
}

// MARK: - Three-Tier Gentle Notification Router

public enum FleetNotificationCategory: String, Codable, CaseIterable, Sendable {
    case dispatchStarted = "opl.fleet.dispatch.started"
    case dispatchFinished = "opl.fleet.dispatch.finished"
    case powerAndFallback = "opl.fleet.power.fallback"
    case flowAttention = "opl.fleet.flow.attention"
}

@MainActor
public final class FleetBridgeNotificationRouter {
    public static let shared = FleetBridgeNotificationRouter()

    public var notificationsEnabled: Bool {
        get { UserDefaults.standard.object(forKey: "OPLFleetNotificationsEnabled") as? Bool ?? true }
        set { UserDefaults.standard.set(newValue, forKey: "OPLFleetNotificationsEnabled") }
    }

    private var deliveredKeys: Set<String> = []
    private var authorizationRequested = false

    public init() {}

    private var canUseSystemNotificationCenter: Bool {
        guard let bundleID = Bundle.main.bundleIdentifier, !bundleID.isEmpty else {
            return false
        }
        return Bundle.main.bundleURL.pathExtension == "app"
    }

    public func requestAuthorizationIfNeeded() {
        guard notificationsEnabled, canUseSystemNotificationCenter, !authorizationRequested else {
            return
        }
        authorizationRequested = true
        UNUserNotificationCenter.current().requestAuthorization(options: [.alert, .sound]) { _, _ in }
    }

    /// Posts a deduplicated L1/L2 macOS notification. Short synchronous `<10s` commands MUST NOT call this.
    public func post(
        dedupKey: String,
        category: FleetNotificationCategory,
        title: String,
        subtitle: String? = nil,
        body: String,
        playSound: Bool = false
    ) {
        guard notificationsEnabled else { return }
        if deliveredKeys.contains(dedupKey) { return }
        deliveredKeys.insert(dedupKey)
        if deliveredKeys.count > 500 {
            deliveredKeys.removeAll(keepingCapacity: true)
            deliveredKeys.insert(dedupKey)
        }

        guard canUseSystemNotificationCenter else { return }
        requestAuthorizationIfNeeded()

        let content = UNMutableNotificationContent()
        content.title = title
        if let subtitle, !subtitle.isEmpty {
            content.subtitle = subtitle
        }
        content.body = body
        content.categoryIdentifier = category.rawValue
        if playSound {
            content.sound = .default
        }

        let request = UNNotificationRequest(
            identifier: dedupKey,
            content: content,
            trigger: nil
        )
        UNUserNotificationCenter.current().add(request)
    }
}
#endif
