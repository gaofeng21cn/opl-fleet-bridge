import AppKit
import BridgePanels
import Foundation

struct DaemonMeta: Decodable, Sendable {
    let pid: Int?
    let version: String?
    let started_at: String?
    let socket_path: String?
    let ipc_dir: String?
    let allowed_roots: String?
    let http_mcp_url: String?
    let approval_policy: String?
}

struct JobMeta: Decodable, Sendable {
    let id: String
    let backend: String?
    let status: String?
    let workdir: String?
    let prompt_preview: String?
    let pid: Int?
    let exit_code: Int?
    let started_at: String?
    let finished_at: String?
    let error: String?
}

struct DaemonBridgeNodeDTO: Decodable, Sendable {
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
    let wake_capable: Bool
    let sleep_capable: Bool
    let is_local: Bool
    let priority: Int?
}

struct DaemonBridgeQueuedJobDTO: Decodable, Sendable {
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

struct DaemonBridgeDispatchDTO: Decodable, Sendable {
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

struct DaemonBridgeNotificationDTO: Decodable, Sendable {
    let id: String
    let category: String
    let title: String
    let subtitle: String?
    let body: String
    let created_at: String
}

struct DaemonFlowAttentionDTO: Decodable, Sendable {
    let needs_action_count: Int?
    let blocked_count: Int?
}

struct DaemonFleetBridgeDTO: Decodable, Sendable {
    let flow_attention: DaemonFlowAttentionDTO?
    let remote_running_jobs: Int?
    let remote_queued_jobs: Int?
    let queued_jobs: [DaemonBridgeQueuedJobDTO]?
    let nodes: [DaemonBridgeNodeDTO]?
    let recent_dispatches: [DaemonBridgeDispatchDTO]?
    let notifications: [DaemonBridgeNotificationDTO]?
}

enum DesktopDriverState: Sendable {
    case custom(path: String)
    case cuaDriver(path: String)
    case dshFallback(path: String)
    case missing
}

enum RuntimeSourceKind: String, Sendable {
    case envOverride = "环境变量"
    case bundled = "App 内置"
    case infoPlist = "配置目录"
    case repoParent = "开发仓库"
    case fallback = "默认路径"
}

struct RuntimeLocation: Sendable {
    let path: String
    let source: RuntimeSourceKind
}

struct StatusSnapshot: Sendable {
    let meta: DaemonMeta?
    let alive: Bool
    let tokenPresent: Bool
    let isAppHosted: Bool
    let fdaGranted: Bool
    let desktopDriver: DesktopDriverState
    let runningCount: Int
    let recentJobs: [JobMeta]
    let fleetBridge: DaemonFleetBridgeDTO?
    let lastError: String?

    static let empty = StatusSnapshot(
        meta: nil, alive: false, tokenPresent: false, isAppHosted: false, fdaGranted: false,
        desktopDriver: .missing, runningCount: 0, recentJobs: [], fleetBridge: nil, lastError: nil
    )
}

@MainActor
private final class HostStateDirectoryWatcher {
    private nonisolated(unsafe) var sources: [DispatchSourceFileSystemObject] = []
    private nonisolated(unsafe) var pending: DispatchWorkItem?
    private let onChange: @MainActor () -> Void

    init(stateDir: String, onChange: @escaping @MainActor () -> Void) {
        self.onChange = onChange
        let fm = FileManager.default
        for dir in [stateDir, "\(stateDir)/jobs"] {
            try? fm.createDirectory(atPath: dir, withIntermediateDirectories: true, attributes: [.posixPermissions: 0o700])
            let fd = open(dir, O_EVTONLY | O_CLOEXEC)
            guard fd >= 0 else { continue }
            let source = DispatchSource.makeFileSystemObjectSource(fileDescriptor: fd, eventMask: [.write, .rename, .delete], queue: .main)
            source.setCancelHandler { close(fd) }
            source.setEventHandler { [weak self] in MainActor.assumeIsolated { self?.schedule() } }
            sources.append(source)
            source.resume()
        }
    }

    private func schedule() {
        guard !sources.isEmpty else { return }
        pending?.cancel()
        let work = DispatchWorkItem { [weak self] in
            MainActor.assumeIsolated {
                self?.pending = nil
                self?.onChange()
            }
        }
        pending = work
        DispatchQueue.main.asyncAfter(deadline: .now() + .milliseconds(90), execute: work)
    }

    func stop() {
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

private enum DaemonPrepResult: Sendable {
    case missingSource(String)
    case missingNode
    case ready(nodePath: String, tsFlags: [String], daemonScript: String, outPath: String, errPath: String)
}

/// Embedded daemon supervisor & `.host` bus publisher hosted in-process by `OPLFleetBridge`.
@MainActor
final class OPLGeminiCompanionMenuDelegate: NSObject {
    private let bridgeBus = FleetBridgeBus()
    private var timer: Timer?
    private var stateDirWatcher: HostStateDirectoryWatcher?
    private var hostedDaemon: Process?
    private var hostedDaemonPid: Int32?
    private var daemonStartedAt: Date?
    private var consecutiveCrashCount = 0
    private var intentionalStop = false
    private var isRestarting = false
    private var lastStartError: String?
    private let stateDir: String
    private let runtimeLocation: RuntimeLocation
    private let allowedRoots: String

    override init() {
        let env = ProcessInfo.processInfo.environment
        let home = NSHomeDirectory()
        self.stateDir = env["OPL_BRIDGE_STATE_DIR"] ?? "/tmp/opl-gemini-companion"
        self.allowedRoots = env["OPL_DAEMON_ALLOWED_ROOTS"] ?? home
        self.runtimeLocation = Self.resolveRuntimeLocation(env: env, home: home)
        super.init()
    }

    private static func resolveRuntimeLocation(env: [String: String], home: String) -> RuntimeLocation {
        let fm = FileManager.default
        if let explicitRepo = env["OPL_BRIDGE_REPO_DIR"], !explicitRepo.isEmpty {
            return RuntimeLocation(path: explicitRepo, source: .envOverride)
        }
        if let resourcePath = Bundle.main.resourcePath, fm.fileExists(atPath: "\(resourcePath)/companion/src/agent-daemon.ts") {
            return RuntimeLocation(path: "\(resourcePath)/companion", source: .bundled)
        }
        let executable = Bundle.main.executableURL ?? URL(fileURLWithPath: CommandLine.arguments[0])
        if let helpersDir = FleetBridgeRuntime.enclosingBridgeHelpersDirectory(for: executable) {
            let companion = helpersDir.deletingLastPathComponent().appendingPathComponent("Resources/companion").path
            if fm.fileExists(atPath: "\(companion)/src/agent-daemon.ts") {
                return RuntimeLocation(path: companion, source: .bundled)
            }
        }
        if let plistRepo = Bundle.main.object(forInfoDictionaryKey: "OPLCompanionRepoDir") as? String,
           !plistRepo.isEmpty, fm.fileExists(atPath: "\(plistRepo)/src/agent-daemon.ts") {
            return RuntimeLocation(path: plistRepo, source: .infoPlist)
        }
        let bundleParent = URL(fileURLWithPath: Bundle.main.bundlePath).deletingLastPathComponent().deletingLastPathComponent().path
        if fm.fileExists(atPath: "\(bundleParent)/src/agent-daemon.ts") {
            return RuntimeLocation(path: bundleParent, source: .repoParent)
        }
        return RuntimeLocation(path: "\(home)/workspace/app/opl-fleet-host", source: .fallback)
    }

    func startEmbedded() {
        ensureSpaceFreeMcpSymlinks()
        ensureHostedDaemonRunning()
        stateDirWatcher = HostStateDirectoryWatcher(stateDir: stateDir) { [weak self] in
            self?.refreshStatusAsync()
        }
        refreshStatusAsync()
        Task { @MainActor [weak self] in
            try? await Task.sleep(nanoseconds: 400_000_000)
            self?.refreshStatusAsync()
        }
        timer = Timer.scheduledTimer(withTimeInterval: 3, repeats: true) { [weak self] _ in
            Task { @MainActor [weak self] in
                self?.ensureHostedDaemonRunning()
                self?.refreshStatusAsync()
            }
        }
    }

    func stopEmbedded() {
        timer?.invalidate()
        timer = nil
        stateDirWatcher?.stop()
        stateDirWatcher = nil
        intentionalStop = true
        hostedDaemon?.terminate()
        hostedDaemon = nil
        hostedDaemonPid = nil
    }

    nonisolated private static func detectDesktopDriver() -> DesktopDriverState {
        let home = NSHomeDirectory()
        let fm = FileManager.default
        if let customBin = ProcessInfo.processInfo.environment["OPL_DESKTOP_MCP_BIN"],
           !customBin.isEmpty, fm.isExecutableFile(atPath: customBin) {
            return .custom(path: customBin)
        }
        let cua = ["\(home)/.local/bin/cua-driver", "/Applications/CuaDriver.app/Contents/MacOS/cua-driver", "/opt/homebrew/bin/cua-driver", "/usr/local/bin/cua-driver"]
        if let found = cua.first(where: { fm.isExecutableFile(atPath: $0) }) { return .cuaDriver(path: found) }
        let dsh = ["\(home)/.local/bin/dsh", "/opt/homebrew/bin/dsh", "/usr/local/bin/dsh"]
        if let found = dsh.first(where: { fm.isExecutableFile(atPath: $0) }) { return .dshFallback(path: found) }
        return .missing
    }

    nonisolated private static func isJobActivelyRunning(_ job: JobMeta) -> Bool {
        FleetBridgeRuntime.isJobActivelyRunning(status: job.status, pid: job.pid.flatMap(Int32.init(exactly:)), startedAt: job.started_at)
    }

    nonisolated private static func loadRecentJobs(stateDir: String, limit: Int = 12) -> (running: Int, recent: [JobMeta]) {
        let jobsDir = "\(stateDir)/jobs"
        guard let files = try? FileManager.default.contentsOfDirectory(atPath: jobsDir) else { return (0, []) }
        let decoder = JSONDecoder()
        let jobs = files.filter { $0.hasSuffix(".json") }.compactMap { name -> JobMeta? in
            guard let data = try? Data(contentsOf: URL(fileURLWithPath: "\(jobsDir)/\(name)")) else { return nil }
            return try? decoder.decode(JobMeta.self, from: data)
        }.sorted { ($0.started_at ?? "") > ($1.started_at ?? "") }
        let running = jobs.filter { isJobActivelyRunning($0) }
        let finished = jobs.filter { !isJobActivelyRunning($0) }
        return (running.count, running + Array(finished.prefix(limit)))
    }

    nonisolated private static func collectSnapshot(stateDir: String, hostedRunning: Bool, errSnapshot: String?) -> StatusSnapshot {
        let (meta, pidAlive, tokenPresent) = loadDaemonMeta(stateDir: stateDir)
        let alive = pidAlive && tokenPresent
        let (runningCount, recentJobs) = loadRecentJobs(stateDir: stateDir)
        let fleetBridge = (try? Data(contentsOf: URL(fileURLWithPath: "\(stateDir)/fleet-bridge-host.json")))
            .flatMap { try? JSONDecoder().decode(DaemonFleetBridgeDTO.self, from: $0) }
        let tokenErr = (pidAlive && !tokenPresent) ? "守护进程令牌已被系统临时目录清理，正在自动重建" : nil
        return StatusSnapshot(
            meta: meta, alive: alive, tokenPresent: tokenPresent, isAppHosted: hostedRunning,
            fdaGranted: FleetBridgeRuntime.hasFullDiskAccess(), desktopDriver: detectDesktopDriver(),
            runningCount: runningCount, recentJobs: recentJobs, fleetBridge: fleetBridge,
            lastError: alive ? nil : (tokenErr ?? errSnapshot)
        )
    }

    func buildHostSlotPayload(from snapshot: StatusSnapshot) -> FleetHostSlotPayload {
        let dto = snapshot.fleetBridge
        var slotStatuses: [String: FleetNodeSlotStatus] = [:]
        let nodes: [FleetBridgeNodeItem] = (dto?.nodes ?? []).map { item in
            if item.max_slots != nil || item.used_slots != nil || !(item.held_exclusive_tags ?? []).isEmpty || !(item.exclusive_tags ?? []).isEmpty {
                let maxS = max(1, item.max_slots ?? 1)
                let usedS = max(0, item.used_slots ?? (item.active_lease_owner != nil ? 1 : 0))
                slotStatuses[item.node_id] = FleetNodeSlotStatus(
                    maxSlots: maxS, usedSlots: usedS, availableSlots: item.available_slots,
                    exclusiveNodeHeld: item.exclusive_node_held ?? false,
                    heldExclusiveTags: item.held_exclusive_tags ?? [],
                    configuredExclusiveTags: item.exclusive_tags ?? [],
                    activeLeaseCount: item.active_lease_count ?? (usedS > 0 ? 1 : 0)
                )
            }
            return FleetBridgeNodeItem(
                nodeId: item.node_id, displayName: item.display_name, site: item.site,
                networkTier: item.network_tier, liveState: FleetNodeLiveState(rawValue: item.live_state) ?? .offline,
                hardwareSummary: item.hardware_summary, labels: item.labels ?? [], cpuCores: item.cpu_cores,
                memoryGb: item.memory_gb, gpuSummary: item.gpu_summary, cpuModel: item.cpu_model,
                activeLeaseOwner: item.active_lease_owner, wakeCapable: item.wake_capable,
                sleepCapable: item.sleep_capable, isLocal: item.is_local, priority: item.priority ?? 500
            )
        }
        let queuedItems: [FleetQueuedJobItem] = (dto?.queued_jobs ?? []).map { q in
            FleetQueuedJobItem(
                queueId: q.queue_id, kind: q.kind ?? "remote_job_start", targetHost: q.target_host ?? "auto",
                priority: q.priority ?? 300, slots: q.slots ?? 1, exclusiveNode: q.exclusive_node ?? false,
                exclusiveTags: q.exclusive_tags ?? [], state: q.state ?? "queued", waitReason: q.wait_reason,
                summary: q.summary ?? q.queue_id, originCarrier: q.origin_carrier, originContext: q.origin_context,
                position: q.position, createdAt: q.created_at ?? "", expiresAt: q.expires_at ?? ""
            )
        }
        let localNodeId = nodes.first(where: \.isLocal)?.nodeId ?? "self-node"
        let isoFrac = ISO8601DateFormatter()
        isoFrac.formatOptions = [.withInternetDateTime, .withFractionalSeconds]
        let isoPlain = ISO8601DateFormatter()
        let parseISO: (String?) -> Date? = { raw in
            guard let raw, !raw.isEmpty else { return nil }
            return isoFrac.date(from: raw) ?? isoPlain.date(from: raw)
        }
        let remoteDispatches: [FleetBridgeDispatchItem] = (dto?.recent_dispatches ?? []).map { d in
            FleetBridgeDispatchItem(
                runId: d.run_id, originNode: d.origin_node, originCarrier: d.origin_carrier,
                originContext: d.origin_context, executedOn: d.executed_on, routeChannel: d.route_channel,
                commandSummary: d.command_summary, status: FleetDispatchStatus(rawValue: d.status) ?? .unknown,
                startedAt: d.started_at, finishedAt: d.finished_at, durationMs: d.duration_ms,
                exitCode: d.exit_code, woken: d.woken ?? false, fallback: d.fallback ?? false,
                timeoutReason: d.timeout_reason.flatMap(FleetTimeoutReason.init(rawValue:)),
                failureExcerpt: d.failure_excerpt, promotedJobId: d.promoted_job_id
            )
        }
        var seenIds = Set(remoteDispatches.map(\.runId))
        let localAgentDispatches: [FleetBridgeDispatchItem] = snapshot.recentJobs.compactMap { job in
            guard !seenIds.contains(job.id), let startedAt = job.started_at else { return nil }
            seenIds.insert(job.id)
            let isLive = Self.isJobActivelyRunning(job)
            let mappedStatus: FleetDispatchStatus = isLive ? .started : {
                switch job.status {
                case "completed", "cancelled", "interrupted": return .completed
                case "timed_out": return .timedOut
                case "failed": return .failed
                default: return .unknown
                }
            }()
            let durationMs: Int? = (!isLive ? parseISO(startedAt).flatMap { s in parseISO(job.finished_at).map { max(0, Int($0.timeIntervalSince(s) * 1000.0)) } } : nil)
            let preview = job.prompt_preview?.trimmingCharacters(in: .whitespacesAndNewlines)
            return FleetBridgeDispatchItem(
                runId: job.id, originNode: localNodeId, originCarrier: job.backend ?? "codex",
                originContext: job.workdir.map { URL(fileURLWithPath: $0).lastPathComponent },
                executedOn: localNodeId, routeChannel: "agent_runner",
                commandSummary: (preview?.isEmpty == false ? preview! : "\(job.backend ?? "agent") 本地代理任务"),
                status: mappedStatus, startedAt: startedAt, finishedAt: job.finished_at,
                durationMs: durationMs, exitCode: job.exit_code, woken: false, fallback: false,
                timeoutReason: mappedStatus == .timedOut ? .execTimeout : nil,
                failureExcerpt: (mappedStatus == .failed || mappedStatus == .timedOut) ? job.error : nil
            )
        }
        return FleetHostSlotPayload(
            daemonAlive: snapshot.alive, daemonVersion: snapshot.meta?.version, fdaGranted: snapshot.fdaGranted,
            localRunningJobs: snapshot.runningCount, remoteRunningJobs: dto?.remote_running_jobs ?? 0,
            remoteQueuedJobs: max(dto?.remote_queued_jobs ?? 0, queuedItems.count),
            nodes: nodes, nodeSlotStatuses: slotStatuses, queuedJobs: queuedItems,
            recentDispatches: remoteDispatches + localAgentDispatches,
            flowNeedsActionCount: dto?.flow_attention?.needs_action_count ?? 0,
            flowBlockedCount: dto?.flow_attention?.blocked_count ?? 0,
            lastError: snapshot.lastError ?? (!snapshot.fdaGranted ? FleetBridgeRuntime.fdaWarningMessage() : nil)
        )
    }

    private func refreshStatusAsync() {
        let hostedRunning = hostedDaemon?.isRunning == true
        let errSnapshot = lastStartError
        let stateDir = self.stateDir
        Task { @MainActor [weak self] in
            let snapshot = await Task.detached(priority: .utility) {
                Self.collectSnapshot(stateDir: stateDir, hostedRunning: hostedRunning, errSnapshot: errSnapshot)
            }.value
            guard let self else { return }
            if hostedRunning, !self.intentionalStop, !self.isRestarting,
               (!snapshot.alive || !snapshot.tokenPresent),
               let startedAt = self.daemonStartedAt, Date().timeIntervalSince(startedAt) >= 5.0 {
                self.restartDaemon()
                return
            }
            try? self.bridgeBus.publishSlot(
                FleetBridgeSlotEnvelope(slotId: .host, appName: "OPL Fleet Host", host: self.buildHostSlotPayload(from: snapshot))
            )
        }
    }

    private func stagePhysicalHostExecBundle(to targetDir: String) -> String? {
        let fm = FileManager.default
        guard fm.fileExists(atPath: "\(runtimeLocation.path)/bin/opl-host-exec.sh"),
              fm.fileExists(atPath: "\(runtimeLocation.path)/bin/opl-host-exec.mjs") else { return nil }
        try? fm.createDirectory(atPath: targetDir, withIntermediateDirectories: true, attributes: [.posixPermissions: 0o755])
        var ok = true
        for (srcName, dstName, perms) in [
            ("opl-host-exec.sh", "opl-host-exec.sh", 0o755),
            ("opl-host-exec.mjs", "opl-host-exec.mjs", 0o755),
            ("opl-host-exec.py", "opl-host-exec.py", 0o755),
            ("lib-node.sh", "lib-node.sh", 0o644),
            ("opl-host-exec.sh", "opl-host-exec", 0o755),
        ] {
            let src = "\(runtimeLocation.path)/bin/\(srcName)"
            guard fm.fileExists(atPath: src) else { continue }
            let dst = "\(targetDir)/\(dstName)"
            if (try? fm.destinationOfSymbolicLink(atPath: dst)) != nil { try? fm.removeItem(atPath: dst) }
            let tmp = "\(dst).tmp.\(UUID().uuidString)"
            do {
                try fm.copyItem(atPath: src, toPath: tmp)
                try? fm.setAttributes([.posixPermissions: perms], ofItemAtPath: tmp)
                if rename(tmp, dst) != 0 { try? fm.removeItem(atPath: tmp); ok = false }
            } catch {
                try? fm.removeItem(atPath: tmp)
                ok = false
            }
        }
        return ok ? "\(targetDir)/opl-host-exec.sh" : nil
    }

    private func ensureSpaceFreeMcpSymlinks() {
        let fm = FileManager.default
        let home = NSHomeDirectory()
        let binDir = "\(home)/.local/bin"
        try? fm.createDirectory(atPath: binDir, withIntermediateDirectories: true)
        let stagedTarget = stagePhysicalHostExecBundle(to: "\(home)/.local/state/opl-fleet/host-exec")
        _ = stagePhysicalHostExecBundle(to: "\(stateDir)/bin")
        if FleetBridgeRuntime.isGeminiAppInstalled(homeDirectory: home) {
            let usersRoot = "\(home)/.gemini/users"
            let users = (try? fm.contentsOfDirectory(atPath: usersRoot)).flatMap { $0.isEmpty ? nil : $0 } ?? ["user1"]
            for u in users { _ = stagePhysicalHostExecBundle(to: "\(usersRoot)/\(u)/.local/bin") }
        }
        for (linkName, scriptName) in [
            ("opl-desktop-mcp", "desktop-mcp.sh"),
            ("opl-agent-runner-mcp", "agent-runner-mcp.sh"),
            ("opl-remote-compute-mcp", "remote-compute-mcp.sh"),
            ("opl-fleet-mcp", "fleet-mcp.sh"),
            ("opl-host-exec", "opl-host-exec.sh"),
        ] {
            let target = (linkName == "opl-host-exec" ? stagedTarget : nil) ?? "\(runtimeLocation.path)/bin/\(scriptName)"
            guard fm.isExecutableFile(atPath: target) else { continue }
            let linkPath = "\(binDir)/\(linkName)"
            if (try? fm.destinationOfSymbolicLink(atPath: linkPath)) == target { continue }
            let staged = "\(binDir)/.\(linkName).\(UUID().uuidString)"
            do {
                try fm.createSymbolicLink(atPath: staged, withDestinationPath: target)
                if rename(staged, linkPath) != 0 { try? fm.removeItem(atPath: staged) }
            } catch { /* ignore */ }
        }
    }

    nonisolated private static func probeNodeVersion(_ path: String) -> (major: Int, minor: Int)? {
        guard let result = EmbeddedLifecycle.captureProcessOutput(URL(fileURLWithPath: path), arguments: ["-p", "process.versions.node"]),
              result.terminationStatus == 0 else { return nil }
        let parts = result.stdout.trimmingCharacters(in: .whitespacesAndNewlines).split(separator: ".")
        guard parts.count >= 2, let major = Int(parts[0]), let minor = Int(parts[1]) else { return nil }
        return (major, minor)
    }

    nonisolated private static func resolveNodeBinary() -> (path: String, tsFlags: [String])? {
        let fm = FileManager.default
        let env = ProcessInfo.processInfo.environment
        let home = NSHomeDirectory()
        var candidates = [env["OPL_FLEET_BRIDGE_NODE_BIN"]].compactMap { $0 }
        if let executable = Bundle.main.executableURL,
           let helpersDir = FleetBridgeRuntime.enclosingBridgeHelpersDirectory(for: executable) {
            candidates.insert(helpersDir.appendingPathComponent("node").path, at: 0)
        }
        candidates += FleetBridgeRuntime.managedNodePaths(home: home)
        if let explicit = env["NODE_BIN"], !explicit.isEmpty { candidates.append(explicit) }
        candidates += ["/opt/homebrew/bin/node", "/usr/local/bin/node", "/usr/bin/node", "\(home)/.volta/bin/node"]
        if let versions = try? fm.contentsOfDirectory(atPath: "\(home)/.nvm/versions/node") {
            candidates += versions.sorted().reversed().map { "\(home)/.nvm/versions/node/\($0)/bin/node" }
        }
        var seen = Set<String>()
        var fallback22: String?
        for path in candidates where seen.insert(path).inserted && fm.isExecutableFile(atPath: path) {
            guard let ver = probeNodeVersion(path) else { continue }
            if ver.major > 22 || (ver.major == 22 && ver.minor >= 18) { return (path, []) }
            if ver.major == 22 && ver.minor >= 6 && fallback22 == nil { fallback22 = path }
        }
        if let fallback22 { return (fallback22, ["--experimental-strip-types"]) }
        if let hydrated = FleetBridgeRuntime.ensureManagedNodeIfMissing(minMajor: 22, minMinor: 6, home: home),
           let ver = probeNodeVersion(hydrated) {
            if ver.major > 22 || (ver.major == 22 && ver.minor >= 18) { return (hydrated, []) }
            if ver.major == 22 && ver.minor >= 6 { return (hydrated, ["--experimental-strip-types"]) }
        }
        return nil
    }

    nonisolated private static func isPidAlive(_ pid: Int) -> Bool {
        guard pid > 0 else { return false }
        return kill(Int32(pid), 0) == 0 || errno == EPERM
    }

    nonisolated private static func loadDaemonMeta(stateDir: String) -> (DaemonMeta?, Bool, Bool) {
        let tokenPresent = FileManager.default.fileExists(atPath: "\(stateDir)/daemon.token")
        guard let data = try? Data(contentsOf: URL(fileURLWithPath: "\(stateDir)/daemon.json")),
              let meta = try? JSONDecoder().decode(DaemonMeta.self, from: data),
              let pid = meta.pid else { return (nil, false, tokenPresent) }
        return (meta, isPidAlive(pid), tokenPresent)
    }

    nonisolated private static func rotateLogIfNeeded(_ logPath: String, maxBytes: UInt64 = 5 * 1024 * 1024) {
        let fm = FileManager.default
        if let size = (try? fm.attributesOfItem(atPath: logPath))?[.size] as? UInt64, size > maxBytes {
            try? fm.removeItem(atPath: "\(logPath).1")
            try? fm.moveItem(atPath: logPath, toPath: "\(logPath).1")
        }
        if !fm.fileExists(atPath: logPath) {
            fm.createFile(atPath: logPath, contents: nil, attributes: [.posixPermissions: 0o600])
        } else {
            try? fm.setAttributes([.posixPermissions: 0o600], ofItemAtPath: logPath)
        }
    }

    private func ensureHostedDaemonRunning() {
        if hostedDaemon?.isRunning == true { return }
        if !Self.loadDaemonMeta(stateDir: stateDir).1 { startHostedDaemon() }
    }

    private func restartDaemon() {
        guard !isRestarting else { return }
        isRestarting = true
        consecutiveCrashCount = 0
        lastStartError = nil
        intentionalStop = true
        let pidToStop = hostedDaemon?.isRunning == true ? hostedDaemon?.processIdentifier : nil
        hostedDaemon?.terminate()
        hostedDaemon = nil
        hostedDaemonPid = nil
        daemonStartedAt = nil
        Task { @MainActor [weak self] in
            await Task.detached(priority: .utility) {
                if let pid = pidToStop, pid > 0 {
                    let deadline = Date().addingTimeInterval(1.5)
                    while Self.isPidAlive(Int(pid)) && Date() < deadline { usleep(40_000) }
                    if Self.isPidAlive(Int(pid)) { kill(pid, SIGKILL); usleep(150_000) }
                }
            }.value
            guard let self else { return }
            self.isRestarting = false
            self.startHostedDaemon()
        }
    }

    private func startHostedDaemon() {
        if hostedDaemon?.isRunning == true { return }
        let runtimeDir = runtimeLocation.path
        let stateDir = self.stateDir
        Task { @MainActor [weak self] in
            let prep = await Task.detached(priority: .utility) { () -> DaemonPrepResult in
                let fm = FileManager.default
                let daemonScript = "\(runtimeDir)/src/agent-daemon.ts"
                guard fm.fileExists(atPath: daemonScript) else { return .missingSource("未找到守护进程源码：\(daemonScript)") }
                guard let nodeResolved = Self.resolveNodeBinary() else { return .missingNode }
                try? fm.createDirectory(atPath: stateDir, withIntermediateDirectories: true, attributes: [.posixPermissions: 0o700])
                try? fm.setAttributes([.posixPermissions: 0o700], ofItemAtPath: stateDir)
                let outPath = "\(stateDir)/daemon.out.log", errPath = "\(stateDir)/daemon.err.log"
                Self.rotateLogIfNeeded(outPath)
                Self.rotateLogIfNeeded(errPath)
                return .ready(nodePath: nodeResolved.path, tsFlags: nodeResolved.tsFlags, daemonScript: daemonScript, outPath: outPath, errPath: errPath)
            }.value
            guard let self else { return }
            switch prep {
            case .missingSource(let message): self.lastStartError = message; self.refreshStatusAsync()
            case .missingNode: self.lastStartError = "未找到兼容的 Node.js（需要 >= 22.18 或 >= 22.6）"; self.refreshStatusAsync()
            case .ready(let nodePath, let tsFlags, let daemonScript, let outPath, let errPath):
                self.launchDaemonProcess(nodePath: nodePath, tsFlags: tsFlags, daemonScript: daemonScript, runtimeDir: runtimeDir, outPath: outPath, errPath: errPath)
            }
        }
    }

    private func launchDaemonProcess(nodePath: String, tsFlags: [String], daemonScript: String, runtimeDir: String, outPath: String, errPath: String) {
        if hostedDaemon?.isRunning == true || Self.loadDaemonMeta(stateDir: stateDir).1 { return }
        let proc = Process()
        proc.executableURL = URL(fileURLWithPath: nodePath)
        proc.arguments = tsFlags + [daemonScript]
        proc.currentDirectoryURL = URL(fileURLWithPath: runtimeDir)
        let home = NSHomeDirectory()
        var env = ProcessInfo.processInfo.environment
        env.removeValue(forKey: "OPL_FLEET_BRIDGE_EMBEDDED")
        env.removeValue(forKey: "OPL_FLEET_BRIDGE_PARENT_PID")
        env["HOME"] = home
        env["OPL_USER_HOME"] = home
        env["OPL_BRIDGE_STATE_DIR"] = stateDir
        env["OPL_DAEMON_ALLOWED_ROOTS"] = allowedRoots
        env["OPL_COMPANION_RUNTIME_DIR"] = runtimeDir
        if env["OPL_FUEL_CORE_BIN"]?.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty != false {
            let fm = FileManager.default
            var fuelCandidates = [Bundle.main.bundleURL.appendingPathComponent("Contents/Helpers/opl-fuel-core").path]
            if let executable = Bundle.main.executableURL,
               let helpersDir = FleetBridgeRuntime.enclosingBridgeHelpersDirectory(for: executable) {
                fuelCandidates.append(helpersDir.appendingPathComponent("opl-fuel-core").path)
            }
            if let fuelBin = fuelCandidates.first(where: { fm.isExecutableFile(atPath: $0) }) {
                env["OPL_FUEL_CORE_BIN"] = fuelBin
            }
        }
        env["PATH"] = "\(home)/.local/bin:/opt/homebrew/bin:/usr/local/bin:/usr/bin:/bin:\(env["PATH"] ?? "")"
        proc.environment = env
        let outHandle = FileHandle(forWritingAtPath: outPath)
        let errHandle = FileHandle(forWritingAtPath: errPath)
        outHandle?.seekToEndOfFile()
        errHandle?.seekToEndOfFile()
        proc.standardOutput = outHandle
        proc.standardError = errHandle
        intentionalStop = false
        let launchedAt = Date()
        proc.terminationHandler = { [weak self] terminated in
            let terminatedPid = terminated.processIdentifier
            Task { @MainActor [weak self] in
                guard let self else { return }
                if self.hostedDaemonPid == terminatedPid { self.hostedDaemon = nil; self.hostedDaemonPid = nil }
                self.refreshStatusAsync()
                guard !self.intentionalStop else { return }
                self.consecutiveCrashCount = Date().timeIntervalSince(launchedAt) >= 30.0 ? 1 : (self.consecutiveCrashCount + 1)
                if self.consecutiveCrashCount > 5 {
                    self.lastStartError = "后台服务连续异常退出，已暂停自动重启（请查看日志或点重启服务）"
                    self.refreshStatusAsync()
                    return
                }
                let delay = min(30.0, pow(2.0, Double(self.consecutiveCrashCount)))
                Task { @MainActor [weak self] in
                    try? await Task.sleep(nanoseconds: UInt64(delay * 1_000_000_000))
                    guard let self, !self.intentionalStop else { return }
                    self.startHostedDaemon()
                }
            }
        }
        do {
            try proc.run()
            try? outHandle?.close()
            try? errHandle?.close()
            hostedDaemon = proc
            hostedDaemonPid = proc.processIdentifier
            daemonStartedAt = launchedAt
            lastStartError = nil
            Task { @MainActor [weak self] in
                try? await Task.sleep(nanoseconds: 500_000_000)
                self?.refreshStatusAsync()
            }
        } catch {
            try? outHandle?.close()
            try? errHandle?.close()
            hostedDaemon = nil
            hostedDaemonPid = nil
            lastStartError = "启动守护进程失败：\(error.localizedDescription)"
            refreshStatusAsync()
        }
    }
}
