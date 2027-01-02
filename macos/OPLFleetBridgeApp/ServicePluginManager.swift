import AppKit
import BridgePanels
import Darwin
import Foundation

private struct LaunchctlEntry: Sendable {
    let pid: Int32?
    let exitCode: Int32?
}

private struct ProbeOutcome: Sendable {
    let state: ServicePluginHealthState
    let detail: String
    let pids: [Int32]
}

private final class HttpProbeResultBox: @unchecked Sendable {
    var statusCode: Int?
    var errorDescription: String?
}

@MainActor
final class ServicePluginManager: ObservableObject {
    @Published private(set) var statuses: [ServicePluginRuntimeStatus] = []

    private let store = ServicePluginConfigStore()
    private let probeQueue = DispatchQueue(label: "io.github.gaofeng21cn.opl-fleet-bridge.service-probe")
    private let actionQueue = DispatchQueue(label: "io.github.gaofeng21cn.opl-fleet-bridge.service-action")

    private var manifests: [ServicePluginManifest] = []
    private var overrides: [String: Bool] = [:]
    private var managedProcesses: [String: [String: Process]] = [:]
    private var retryAfter: [String: Date] = [:]
    private var startedAtByKey: [String: Date] = [:]
    private var rapidExitStrikes: [String: Int] = [:]
    private var processErrors: [String: String] = [:]
    private var transitionEpochs: [String: UInt64] = [:]
    private var stoppingPluginIDs: Set<String> = []
    private var didSweepInitialOrphans = false
    private var lastProbeAt: Date = .distantPast
    private var probeInFlight = false
    private var isQuitting = false

    func reconcile(isQuitting: Bool) {
        self.isQuitting = isQuitting
        manifests = store.loadManifests()
        overrides = store.readEnabledOverrides()

        if !didSweepInitialOrphans && !manifests.isEmpty {
            didSweepInitialOrphans = true
            sweepStartupOrphans(for: manifests)
        }

        let activeIDs = Set(manifests.map(\.id))
        for staleID in managedProcesses.keys where !activeIDs.contains(staleID) {
            stopManagedProcessesAsync(pluginID: staleID, specs: [])
        }

        for manifest in manifests where manifest.driver == .process && !stoppingPluginIDs.contains(manifest.id) {
            if store.isEnabled(manifest, overrides: overrides) && !isQuitting {
                ensureProcessesRunning(manifest)
            } else if managedProcesses[manifest.id] != nil {
                stopManagedProcessesAsync(pluginID: manifest.id, specs: manifest.processes)
            }
        }

        if statuses.isEmpty && !manifests.isEmpty {
            statuses = manifests.map { manifest in
                let enabled = store.isEnabled(manifest, overrides: overrides)
                return makeStatus(
                    manifest,
                    enabled: enabled,
                    state: enabled ? .starting : .stopped,
                    detail: enabled ? "正在探活" : "已停用",
                    pids: currentManagedPids(for: manifest.id),
                    homeDir: NSHomeDirectory(),
                    updatedAt: Date()
                )
            }
        }
    }

    func probeIfDue(interval: TimeInterval = 10.0, onUpdated: @escaping @MainActor () -> Void) {
        guard !manifests.isEmpty else {
            if !statuses.isEmpty {
                statuses = []
                try? store.writeStatusSnapshot(ServicePluginSnapshot(bridgePid: getpid(), plugins: []))
                onUpdated()
            }
            return
        }
        guard !probeInFlight, Date().timeIntervalSince(lastProbeAt) >= interval else { return }
        runProbe(onUpdated: onUpdated)
    }

    func refreshNow(onUpdated: @escaping @MainActor () -> Void) {
        reconcile(isQuitting: isQuitting)
        runProbe(onUpdated: onUpdated)
    }

    func setEnabled(id: String, enabled: Bool, onUpdated: @escaping @MainActor () -> Void) {
        var next = store.readEnabledOverrides()
        next[id] = enabled
        do {
            try store.writeEnabledOverrides(next)
            overrides = next
        } catch {
            processErrors[id] = "保存开关失败: \(error.localizedDescription)"
            return
        }
        guard let manifest = manifests.first(where: { $0.id == id }) else {
            refreshNow(onUpdated: onUpdated)
            return
        }
        if manifest.driver == .process {
            clearRetryBackoff(for: id)
            processErrors[id] = nil
            if enabled {
                let epoch = advanceEpoch(for: id)
                if stoppingPluginIDs.contains(id) {
                    runAsyncAndFinish(onUpdated: nil) { [weak self] in
                        Task { @MainActor [weak self] in
                            guard let self, self.transitionEpochs[id] == epoch, !self.isQuitting else { return }
                            self.stoppingPluginIDs.remove(id)
                            if self.store.isEnabled(manifest, overrides: self.overrides) {
                                self.ensureProcessesRunning(manifest)
                            }
                            self.refreshNow(onUpdated: onUpdated)
                        }
                    }
                    return
                }
                ensureProcessesRunning(manifest)
                scheduleProbe(after: 0.6, onUpdated: onUpdated)
                refreshNow(onUpdated: onUpdated)
            } else {
                stopManagedProcessesAsync(pluginID: id, specs: manifest.processes, includeResiduals: true) { [weak self] epoch in
                    guard let self, self.transitionEpochs[id] == epoch else { return }
                    self.refreshNow(onUpdated: onUpdated)
                }
                refreshNow(onUpdated: onUpdated)
            }
            return
        }
        guard let spec = manifest.launchd else { return }
        let uid = getuid()
        let plistPath = spec.plistPath.map { ServicePluginConfigStore.expandTilde($0) }
            ?? "\(NSHomeDirectory())/Library/LaunchAgents/\(spec.label).plist"
        runAsyncAndFinish(onUpdated: onUpdated) {
            if enabled {
                _ = Self.runCommand("/bin/launchctl", ["enable", "gui/\(uid)/\(spec.label)"])
                _ = Self.runCommand("/bin/launchctl", ["bootstrap", "gui/\(uid)", plistPath])
            } else {
                _ = Self.runCommand("/bin/launchctl", ["bootout", "gui/\(uid)/\(spec.label)"])
            }
        }
    }

    func restart(id: String, onUpdated: @escaping @MainActor () -> Void) {
        guard let manifest = manifests.first(where: { $0.id == id }) else { return }
        if manifest.driver == .process {
            clearRetryBackoff(for: id)
            processErrors[id] = nil
            stopManagedProcessesAsync(pluginID: id, specs: manifest.processes, includeResiduals: true) { [weak self] epoch in
                guard let self, self.transitionEpochs[id] == epoch, !self.isQuitting else { return }
                if let latest = self.manifests.first(where: { $0.id == id }),
                   self.store.isEnabled(latest, overrides: self.overrides) {
                    self.ensureProcessesRunning(latest)
                }
                self.refreshNow(onUpdated: onUpdated)
                self.scheduleProbe(after: 0.8, expectedPlugin: id, expectedEpoch: epoch, onUpdated: onUpdated)
            }
            return
        }
        guard let label = manifest.launchd?.label else { return }
        let uid = getuid()
        runAsyncAndFinish(onUpdated: onUpdated) {
            _ = Self.runCommand("/bin/launchctl", ["kickstart", "-k", "gui/\(uid)/\(label)"])
        }
    }

    func runNow(id: String, onUpdated: @escaping @MainActor () -> Void) {
        guard let manifest = manifests.first(where: { $0.id == id }),
              manifest.driver == .launchd,
              let spec = manifest.launchd,
              spec.allowRunNow else { return }
        if let custom = spec.runNowCommand, let exe = custom.first {
            let expandedExe = ServicePluginConfigStore.expandTilde(exe)
            let args = custom.dropFirst().map { ServicePluginConfigStore.expandTilde($0) }
            runAsyncAndFinish(onUpdated: onUpdated) {
                _ = Self.runCommand(expandedExe, args, timeout: 900)
            }
            return
        }
        let uid = getuid()
        runAsyncAndFinish(onUpdated: onUpdated) {
            _ = Self.runCommand("/bin/launchctl", ["kickstart", "-p", "gui/\(uid)/\(spec.label)"])
        }
    }

    func openWebUI(id: String) {
        guard let url = manifests.first(where: { $0.id == id })?.resolvedWebURL else { return }
        NSWorkspace.shared.open(url)
    }

    func openLog(id: String) {
        guard let manifest = manifests.first(where: { $0.id == id }),
              let logPath = (manifest.logPath ?? manifest.processes.first?.logPath)
                  .flatMap({ $0.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty ? nil : ServicePluginConfigStore.expandTilde($0) })
        else { return }
        let url = URL(fileURLWithPath: logPath)
        NSWorkspace.shared.open(FileManager.default.fileExists(atPath: url.path) ? url : url.deletingLastPathComponent())
    }

    func openPluginsFolder() {
        let dir = store.preferredPluginsDirectoryURL()
        if !FileManager.default.fileExists(atPath: dir.path) {
            try? FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        }
        NSWorkspace.shared.open(dir)
    }

    func stopAllManagedProcesses() {
        isQuitting = true
        let allPids = Array(allOwnedManagedRootPIDs())
        managedProcesses.removeAll()
        stoppingPluginIDs.removeAll()
        allPids.forEach { EmbeddedLifecycle.terminateProcessTree(rootPid: $0, graceSeconds: 2.0) }
    }

    private func runAsyncAndFinish(onUpdated: (@MainActor () -> Void)?, _ work: @escaping @Sendable () -> Void) {
        actionQueue.async { [weak self] in
            work()
            guard let onUpdated else { return }
            Task { @MainActor [weak self] in
                self?.refreshNow(onUpdated: onUpdated)
            }
        }
    }

    private func scheduleProbe(
        after delay: TimeInterval,
        expectedPlugin: String? = nil,
        expectedEpoch: UInt64? = nil,
        onUpdated: @escaping @MainActor () -> Void
    ) {
        DispatchQueue.main.asyncAfter(deadline: .now() + delay) { [weak self] in
            Task { @MainActor [weak self] in
                guard let self, !self.isQuitting else { return }
                if let expectedPlugin, let expectedEpoch, self.transitionEpochs[expectedPlugin] != expectedEpoch { return }
                self.runProbe(onUpdated: onUpdated)
            }
        }
    }

    private func advanceEpoch(for pluginID: String) -> UInt64 {
        let next = (transitionEpochs[pluginID] ?? 0) + 1
        transitionEpochs[pluginID] = next
        return next
    }

    private func clearRetryBackoff(for pluginID: String) {
        let prefix = "\(pluginID):"
        retryAfter = retryAfter.filter { !$0.key.hasPrefix(prefix) }
        rapidExitStrikes = rapidExitStrikes.filter { !$0.key.hasPrefix(prefix) }
    }

    private func allOwnedManagedRootPIDs() -> Set<pid_t> {
        Set(managedProcesses.values.flatMap(\.values).filter(\.isRunning).map(\.processIdentifier).filter { $0 > 1 })
    }

    private func sweepStartupOrphans(for loadedManifests: [ServicePluginManifest]) {
        let owned = allOwnedManagedRootPIDs()
        let home = NSHomeDirectory()
        for manifest in loadedManifests where manifest.driver == .process && !manifest.processes.isEmpty {
            let orphans = ServicePluginProcessReaper.matchingResidualPIDs(
                for: manifest.processes,
                home: home,
                ownedRootPIDs: owned,
                requireOrphanedParent: true
            )
            if !orphans.isEmpty {
                reapResidualsThenEnsureRunning(pluginID: manifest.id, targetPids: orphans)
            }
        }
    }

    private func terminateTargetsAsync(pluginID: String, targetPids: [pid_t], onCompleted: (@MainActor (UInt64) -> Void)? = nil) {
        let epoch = advanceEpoch(for: pluginID)
        guard !targetPids.isEmpty else {
            stoppingPluginIDs.remove(pluginID)
            onCompleted?(epoch)
            return
        }
        stoppingPluginIDs.insert(pluginID)
        targetPids.forEach { _ = kill($0, SIGTERM) }
        actionQueue.async { [weak self] in
            targetPids.forEach { EmbeddedLifecycle.terminateProcessTree(rootPid: $0, graceSeconds: 2.0) }
            Task { @MainActor [weak self] in
                guard let self else { return }
                if self.transitionEpochs[pluginID] == epoch {
                    self.stoppingPluginIDs.remove(pluginID)
                }
                onCompleted?(epoch)
            }
        }
    }

    private func reapResidualsThenEnsureRunning(pluginID: String, targetPids: [pid_t]) {
        terminateTargetsAsync(pluginID: pluginID, targetPids: targetPids) { [weak self] _ in
            guard let self, !self.isQuitting,
                  let current = self.manifests.first(where: { $0.id == pluginID }),
                  self.store.isEnabled(current, overrides: self.overrides) else { return }
            self.ensureProcessesRunning(current)
            self.runProbe {}
        }
    }

    private func ensureProcessesRunning(_ manifest: ServicePluginManifest) {
        guard !stoppingPluginIDs.contains(manifest.id) else { return }
        var current = managedProcesses[manifest.id] ?? [:]
        let now = Date()
        let home = NSHomeDirectory()
        for spec in manifest.processes {
            if let existing = current[spec.name], existing.isRunning { continue }
            let retryKey = "\(manifest.id):\(spec.name)"
            if let waitUntil = retryAfter[retryKey], waitUntil > now { continue }

            let forceAllUnowned = (rapidExitStrikes[retryKey] ?? 0) >= 2
            let ownedRoots = allOwnedManagedRootPIDs()
                .union(current.values.filter(\.isRunning).map(\.processIdentifier).filter { $0 > 1 })
            let blocking = ServicePluginProcessReaper.matchingResidualPIDs(
                for: [spec],
                home: home,
                ownedRootPIDs: ownedRoots,
                requireOrphanedParent: !forceAllUnowned
            )
            if !blocking.isEmpty {
                rapidExitStrikes[retryKey] = 0
                managedProcesses[manifest.id] = current
                processErrors[manifest.id] = "正在自动清理残留冲突进程（\(blocking.map(String.init).joined(separator: ","))）"
                reapResidualsThenEnsureRunning(pluginID: manifest.id, targetPids: blocking)
                return
            }

            let proc = Process()
            proc.executableURL = URL(fileURLWithPath: ServicePluginConfigStore.expandTilde(spec.executable))
            proc.arguments = spec.arguments.map { ServicePluginConfigStore.expandTilde($0) }
            if let wd = spec.workingDirectory, !wd.isEmpty {
                proc.currentDirectoryURL = URL(fileURLWithPath: ServicePluginConfigStore.expandTilde(wd), isDirectory: true)
            }
            var env = ProcessInfo.processInfo.environment
            env["PATH"] = "\(home)/.local/bin:/opt/homebrew/bin:/usr/local/bin:/usr/bin:/bin:\(env["PATH"] ?? "")"
            spec.environment.forEach { env[$0.key] = ServicePluginConfigStore.expandTilde($0.value, home: home) }
            proc.environment = env

            let outHandle = openAppendLog(spec.logPath)
            let errHandle = openAppendLog(spec.stderrLogPath ?? spec.logPath)
            proc.standardOutput = outHandle ?? FileHandle.nullDevice
            proc.standardError = errHandle ?? outHandle ?? FileHandle.nullDevice

            let pluginID = manifest.id
            let procName = spec.name
            let delay = spec.restartDelaySeconds
            let launchTime = Date()
            startedAtByKey[retryKey] = launchTime
            proc.terminationHandler = { [weak self] terminated in
                try? outHandle?.close()
                if errHandle !== outHandle { try? errHandle?.close() }
                let code = terminated.terminationStatus
                Task { @MainActor [weak self] in
                    guard let self, self.managedProcesses[pluginID]?[procName] === terminated else { return }
                    self.managedProcesses[pluginID]?.removeValue(forKey: procName)
                    let uptime = Date().timeIntervalSince(self.startedAtByKey[retryKey] ?? launchTime)
                    self.rapidExitStrikes[retryKey] = (code != 0 && uptime < 12.0) ? (self.rapidExitStrikes[retryKey] ?? 0) + 1 : 0
                    if !self.isQuitting, !self.stoppingPluginIDs.contains(pluginID),
                       self.store.isEnabled(manifest, overrides: self.overrides) {
                        self.retryAfter[retryKey] = Date().addingTimeInterval(delay)
                        self.processErrors[pluginID] = "\(procName) 已退出（\(code)），正在重启"
                    }
                }
            }
            do {
                try proc.run()
                current[spec.name] = proc
                processErrors[manifest.id] = nil
            } catch {
                try? outHandle?.close()
                if errHandle !== outHandle { try? errHandle?.close() }
                retryAfter[retryKey] = Date().addingTimeInterval(max(delay, 5.0))
                processErrors[manifest.id] = "\(spec.name) 启动失败: \(error.localizedDescription)"
            }
        }
        managedProcesses[manifest.id] = current
    }

    private func stopManagedProcessesAsync(
        pluginID: String,
        specs: [ServicePluginProcessSpec],
        includeResiduals: Bool = false,
        onCompleted: (@MainActor (UInt64) -> Void)? = nil
    ) {
        let ownedPids = (managedProcesses.removeValue(forKey: pluginID) ?? [:])
            .values.filter(\.isRunning).map(\.processIdentifier).filter { $0 > 1 }
        let residuals = (includeResiduals && !specs.isEmpty)
            ? ServicePluginProcessReaper.matchingResidualPIDs(
                for: specs,
                ownedRootPIDs: allOwnedManagedRootPIDs().union(ownedPids),
                requireOrphanedParent: false
            )
            : []
        terminateTargetsAsync(pluginID: pluginID, targetPids: Array(Set(ownedPids + residuals)).sorted(), onCompleted: onCompleted)
    }

    private func openAppendLog(_ rawPath: String?) -> FileHandle? {
        guard let rawPath, !rawPath.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty else { return nil }
        let expanded = ServicePluginConfigStore.expandTilde(rawPath)
        EmbeddedLifecycle.rotateLogFileIfNeeded(at: expanded, maxBytes: 10 * 1024 * 1024, permissions: 0o644)
        guard let handle = try? FileHandle(forWritingTo: URL(fileURLWithPath: expanded)) else { return nil }
        _ = try? handle.seekToEnd()
        return handle
    }

    private func currentManagedPids(for pluginID: String) -> [Int32] {
        (managedProcesses[pluginID] ?? [:]).values.filter(\.isRunning).map(\.processIdentifier).sorted()
    }

    private nonisolated func makeStatus(
        _ manifest: ServicePluginManifest,
        enabled: Bool,
        state: ServicePluginHealthState,
        detail: String,
        pids: [Int32],
        homeDir: String,
        updatedAt: Date
    ) -> ServicePluginRuntimeStatus {
        let rawLog = manifest.logPath ?? manifest.processes.first?.logPath
        let logPath = rawLog.flatMap {
            $0.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty ? nil : ServicePluginConfigStore.expandTilde($0, home: homeDir)
        }
        return ServicePluginRuntimeStatus(
            id: manifest.id,
            title: manifest.title,
            summary: manifest.summary,
            category: manifest.category,
            symbol: manifest.resolvedSymbol,
            driver: manifest.driver,
            enabled: enabled,
            state: state,
            detail: detail,
            pids: pids,
            logPath: logPath,
            webURL: manifest.resolvedWebURLString,
            webLabel: manifest.resolvedWebLabel,
            canRestart: manifest.driver == .process || manifest.launchd?.kind != "scheduled",
            canRunNow: manifest.driver == .launchd && (manifest.launchd?.allowRunNow ?? false),
            updatedAt: updatedAt
        )
    }

    private func runProbe(onUpdated: @escaping @MainActor () -> Void) {
        guard !probeInFlight else { return }
        probeInFlight = true
        lastProbeAt = Date()
        let manifestsCopy = manifests
        let overridesCopy = overrides
        let pidsMap = Dictionary(uniqueKeysWithValues: manifestsCopy.map { ($0.id, currentManagedPids(for: $0.id)) })
        let errorsCopy = processErrors
        let storeCopy = store
        let homeDir = NSHomeDirectory()

        probeQueue.async { [weak self] in
            guard let self else { return }
            let launchctlMap = Self.readLaunchctlMap()
            let now = Date()
            let nextStatuses = manifestsCopy.map { manifest -> ServicePluginRuntimeStatus in
                let enabled = storeCopy.isEnabled(manifest, overrides: overridesCopy)
                let outcome = Self.evaluateManifest(
                    manifest,
                    enabled: enabled,
                    managedPids: pidsMap[manifest.id] ?? [],
                    managedError: errorsCopy[manifest.id],
                    launchctlMap: launchctlMap,
                    homeDir: homeDir,
                    now: now
                )
                return self.makeStatus(manifest, enabled: enabled, state: outcome.state, detail: outcome.detail, pids: outcome.pids, homeDir: homeDir, updatedAt: now)
            }
            try? storeCopy.writeStatusSnapshot(ServicePluginSnapshot(updatedAt: now, bridgePid: getpid(), plugins: nextStatuses))
            Task { @MainActor [weak self] in
                guard let self else { return }
                self.probeInFlight = false
                self.statuses = nextStatuses
                onUpdated()
            }
        }
    }

    private nonisolated static func evaluateManifest(
        _ manifest: ServicePluginManifest,
        enabled: Bool,
        managedPids: [Int32],
        managedError: String?,
        launchctlMap: [String: LaunchctlEntry],
        homeDir: String,
        now: Date
    ) -> ProbeOutcome {
        guard enabled else { return ProbeOutcome(state: .stopped, detail: "已停用", pids: []) }
        if manifest.driver == .process {
            let expected = manifest.processes.count
            if managedPids.count < expected {
                return ProbeOutcome(state: .failed, detail: managedError ?? "进程未全部就绪（\(managedPids.count)/\(expected)）", pids: managedPids)
            }
            if let health = manifest.health {
                if health.type == "tcp" { return probeTCP(health, fallbackPids: managedPids) }
                if health.type == "http" { return probeHTTP(health, fallbackPids: managedPids) }
            }
            return ProbeOutcome(state: .healthy, detail: managedPids.isEmpty ? "运行中" : managedPids.map { "PID \($0)" }.joined(separator: ", "), pids: managedPids)
        }
        guard let launchd = manifest.launchd else { return ProbeOutcome(state: .failed, detail: "缺少 launchd 配置", pids: []) }
        guard let lcEntry = launchctlMap[launchd.label] else { return ProbeOutcome(state: .failed, detail: "未加载（launchd）", pids: []) }
        let livePids = lcEntry.pid.map { [$0] } ?? []
        if let health = manifest.health {
            switch health.type {
            case "http":
                let out = probeHTTP(health, fallbackPids: livePids)
                return (out.state != .healthy && lcEntry.pid != nil) ? ProbeOutcome(state: .degraded, detail: out.detail, pids: livePids) : out
            case "tcp":
                return probeTCP(health, fallbackPids: livePids)
            case "receipt":
                return probeReceipt(health, launchdEntry: lcEntry, homeDir: homeDir, now: now)
            default: break
            }
        }
        if launchd.kind == "scheduled" || manifest.category == .scheduled {
            let exit = lcEntry.exitCode ?? 0
            return ProbeOutcome(state: exit == 0 ? .healthy : .failed, detail: exit == 0 ? "最近退出 0" : "最近退出码 \(exit)", pids: livePids)
        }
        if let pid = lcEntry.pid { return ProbeOutcome(state: .healthy, detail: "PID \(pid)", pids: [pid]) }
        return ProbeOutcome(state: .failed, detail: "未运行（exit=\(lcEntry.exitCode.map(String.init) ?? "-")）", pids: [])
    }

    private nonisolated static func probeTCP(_ health: ServicePluginHealthSpec, fallbackPids: [Int32]) -> ProbeOutcome {
        let timeoutMs = max(200, min(5_000, Int((health.timeoutSeconds ?? 1.5) * 1000)))
        var endpoints = health.endpoints ?? []
        if endpoints.isEmpty, let host = health.host, let port = health.port {
            endpoints = [ServicePluginEndpoint(host: host, port: port, label: nil)]
        }
        guard !endpoints.isEmpty else { return ProbeOutcome(state: .healthy, detail: "进程运行中", pids: fallbackPids) }
        var okLabels: [String] = [], failLabels: [String] = []
        for ep in endpoints {
            if canConnectTCP(host: ep.host, port: ep.port, timeoutMs: timeoutMs) { okLabels.append(ep.label ?? ":\(ep.port)") }
            else { failLabels.append(ep.label ?? ":\(ep.port)") }
        }
        if failLabels.isEmpty { return ProbeOutcome(state: .healthy, detail: "\(okLabels.joined(separator: " / ")) 就绪", pids: fallbackPids) }
        if !okLabels.isEmpty { return ProbeOutcome(state: .degraded, detail: "\(okLabels.joined(separator: "/")) 正常 · \(failLabels.joined(separator: "/")) 不通", pids: fallbackPids) }
        return ProbeOutcome(state: .failed, detail: "\(failLabels.joined(separator: " / ")) 端口不可达", pids: fallbackPids)
    }

    private nonisolated static func probeHTTP(_ health: ServicePluginHealthSpec, fallbackPids: [Int32]) -> ProbeOutcome {
        guard let rawURL = health.url, let url = URL(string: rawURL) else {
            return ProbeOutcome(state: .failed, detail: "无效健康检查 URL", pids: fallbackPids)
        }
        let timeout = max(0.5, min(5.0, health.timeoutSeconds ?? 2.0))
        var request = URLRequest(url: url, cachePolicy: .reloadIgnoringLocalCacheData, timeoutInterval: timeout)
        request.httpMethod = "GET"
        let box = HttpProbeResultBox()
        let sem = DispatchSemaphore(value: 0)
        let cfg = URLSessionConfiguration.ephemeral
        cfg.connectionProxyDictionary = [:]
        cfg.timeoutIntervalForRequest = timeout
        cfg.timeoutIntervalForResource = timeout
        let session = URLSession(configuration: cfg)
        session.dataTask(with: request) { _, response, error in
            box.statusCode = (response as? HTTPURLResponse)?.statusCode
            box.errorDescription = error?.localizedDescription
            sem.signal()
        }.resume()
        _ = sem.wait(timeout: .now() + timeout + 0.3)
        session.finishTasksAndInvalidate()
        if let code = box.statusCode, (200..<400).contains(code) {
            return ProbeOutcome(state: .healthy, detail: "\(fallbackPids.first.map { "PID \($0) · " } ?? "")HTTP \(code)", pids: fallbackPids)
        }
        return ProbeOutcome(state: .failed, detail: box.statusCode.map { "HTTP \($0)" } ?? (box.errorDescription ?? "请求超时"), pids: fallbackPids)
    }

    private nonisolated static func probeReceipt(
        _ health: ServicePluginHealthSpec,
        launchdEntry: LaunchctlEntry?,
        homeDir: String,
        now: Date
    ) -> ProbeOutcome {
        let livePids = launchdEntry?.pid.map { [$0] } ?? []
        guard let rawPath = health.receiptPath else {
            let exit = launchdEntry?.exitCode ?? 0
            return ProbeOutcome(state: exit == 0 ? .healthy : .failed, detail: "exit=\(exit)", pids: livePids)
        }
        guard let data = try? Data(contentsOf: URL(fileURLWithPath: ServicePluginConfigStore.expandTilde(rawPath, home: homeDir))),
              let obj = (try? JSONSerialization.jsonObject(with: data)) as? [String: Any] else {
            return ProbeOutcome(state: .failed, detail: "缺少运行回执", pids: livePids)
        }
        let status = (obj["status"] as? String) ?? (obj["state"] as? String) ?? ""
        let lower = status.lowercased()
        let updatedRaw = (obj["finished_at"] as? String) ?? (obj["updated_at"] as? String)
        let ageHours = updatedRaw.flatMap { parseISO8601Date($0) }.map { now.timeIntervalSince($0) / 3600.0 }
        let ageTag = ageHours.map { String(format: "%.1fh前", max(0, $0)) } ?? ""
        let summary = (obj["summary"] as? String)?.trimmingCharacters(in: .whitespacesAndNewlines)
        if ["ok", "completed", "succeeded", "current"].contains(lower) {
            if let ageHours, ageHours > (health.staleHours ?? 30.0) {
                return ProbeOutcome(state: .degraded, detail: "回执陈旧（\(ageTag)）", pids: livePids)
            }
            if let summary, !summary.isEmpty {
                let short = summary.count > 44 ? String(summary.prefix(44)) + "…" : summary
                return ProbeOutcome(state: .healthy, detail: ageTag.isEmpty ? short : "\(ageTag) · \(short)", pids: livePids)
            }
            return ProbeOutcome(state: .healthy, detail: ageTag.isEmpty ? status : "\(status)（\(ageTag)）", pids: livePids)
        }
        if lower == "degraded" { return ProbeOutcome(state: .degraded, detail: summary ?? "降级", pids: livePids) }
        return ProbeOutcome(state: .failed, detail: summary ?? "异常（\(status.isEmpty ? "unknown" : status)）", pids: livePids)
    }

    private nonisolated static func parseISO8601Date(_ value: String) -> Date? {
        let f = ISO8601DateFormatter()
        f.formatOptions = [.withInternetDateTime, .withFractionalSeconds]
        if let d = f.date(from: value) { return d }
        f.formatOptions = [.withInternetDateTime]
        return f.date(from: value)
    }

    private nonisolated static func canConnectTCP(host: String, port: Int, timeoutMs: Int) -> Bool {
        var hints = addrinfo()
        hints.ai_family = AF_UNSPEC
        hints.ai_socktype = SOCK_STREAM
        var res: UnsafeMutablePointer<addrinfo>?
        guard getaddrinfo(host, String(port), &hints, &res) == 0, let first = res else { return false }
        defer { freeaddrinfo(res) }
        var ptr: UnsafeMutablePointer<addrinfo>? = first
        while let info = ptr {
            let fd = Darwin.socket(info.pointee.ai_family, info.pointee.ai_socktype, info.pointee.ai_protocol)
            if fd >= 0 {
                _ = fcntl(fd, F_SETFL, fcntl(fd, F_GETFL, 0) | O_NONBLOCK)
                if Darwin.connect(fd, info.pointee.ai_addr, info.pointee.ai_addrlen) == 0 {
                    Darwin.close(fd)
                    return true
                }
                if errno == EINPROGRESS {
                    var pfd = pollfd(fd: fd, events: Int16(POLLOUT), revents: 0)
                    if Darwin.poll(&pfd, 1, Int32(timeoutMs)) > 0, (pfd.revents & Int16(POLLOUT)) != 0 {
                        var soError: Int32 = 0
                        var len = socklen_t(MemoryLayout<Int32>.size)
                        if getsockopt(fd, SOL_SOCKET, SO_ERROR, &soError, &len) == 0 && soError == 0 {
                            Darwin.close(fd)
                            return true
                        }
                    }
                }
                Darwin.close(fd)
            }
            ptr = info.pointee.ai_next
        }
        return false
    }

    private nonisolated static func readLaunchctlMap() -> [String: LaunchctlEntry] {
        guard let result = EmbeddedLifecycle.captureProcessOutput(URL(fileURLWithPath: "/bin/launchctl"), arguments: ["list"], timeoutSeconds: 10.0),
              result.terminationStatus == 0 else { return [:] }
        var out: [String: LaunchctlEntry] = [:]
        for line in result.stdout.split(separator: "\n").dropFirst() {
            let parts = line.split(separator: "\t", omittingEmptySubsequences: false)
            if parts.count == 3 {
                out[String(parts[2])] = LaunchctlEntry(pid: Int32(parts[0]), exitCode: Int32(parts[1]))
            }
        }
        return out
    }

    @discardableResult
    private nonisolated static func runCommand(_ executable: String, _ arguments: [String], timeout: TimeInterval = 15) -> Int32 {
        EmbeddedLifecycle.captureProcessOutput(URL(fileURLWithPath: executable), arguments: arguments, timeoutSeconds: timeout)?.terminationStatus ?? -1
    }
}
