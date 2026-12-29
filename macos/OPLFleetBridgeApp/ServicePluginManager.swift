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
            _ = stopManagedProcessesAsync(pluginID: staleID, specs: [])
        }

        for manifest in manifests where manifest.driver == .process {
            if stoppingPluginIDs.contains(manifest.id) {
                continue
            }
            let enabled = store.isEnabled(manifest, overrides: overrides)
            if enabled && !isQuitting {
                ensureProcessesRunning(manifest)
            } else if managedProcesses[manifest.id] != nil {
                _ = stopManagedProcessesAsync(pluginID: manifest.id, specs: manifest.processes)
            }
        }

        if statuses.isEmpty && !manifests.isEmpty {
            statuses = manifests.map { manifest in
                let enabled = store.isEnabled(manifest, overrides: overrides)
                return ServicePluginRuntimeStatus(
                    id: manifest.id,
                    title: manifest.title,
                    summary: manifest.summary,
                    category: manifest.category,
                    symbol: manifest.resolvedSymbol,
                    driver: manifest.driver,
                    enabled: enabled,
                    state: enabled ? .starting : .stopped,
                    detail: enabled ? "正在探活" : "已停用",
                    pids: currentManagedPids(for: manifest.id),
                    logPath: resolvedLogPath(manifest),
                    webURL: manifest.resolvedWebURLString,
                    webLabel: manifest.resolvedWebLabel,
                    canRestart: true,
                    canRunNow: false
                )
            }
        }
    }

    func probeIfDue(interval: TimeInterval = 10.0, onUpdated: @escaping @MainActor () -> Void) {
        guard !manifests.isEmpty else {
            if !statuses.isEmpty {
                statuses = []
                persistSnapshot([])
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
                    actionQueue.async { [weak self] in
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
                DispatchQueue.main.asyncAfter(deadline: .now() + 0.6) { [weak self] in
                    Task { @MainActor [weak self] in
                        self?.refreshNow(onUpdated: onUpdated)
                    }
                }
                refreshNow(onUpdated: onUpdated)
            } else {
                let epoch = stopManagedProcessesAsync(
                    pluginID: id,
                    specs: manifest.processes,
                    includeResiduals: true
                ) { [weak self] finishedEpoch in
                    guard let self, self.transitionEpochs[id] == finishedEpoch else { return }
                    self.refreshNow(onUpdated: onUpdated)
                }
                _ = epoch
                refreshNow(onUpdated: onUpdated)
            }
            return
        }

        guard let launchdSpec = manifest.launchd else { return }
        let uid = getuid()
        let label = launchdSpec.label
        let plistPath = launchdSpec.plistPath.map { ServicePluginConfigStore.expandTilde($0) }
            ?? "\(NSHomeDirectory())/Library/LaunchAgents/\(label).plist"
        actionQueue.async { [weak self] in
            if enabled {
                _ = Self.runCommand("/bin/launchctl", ["enable", "gui/\(uid)/\(label)"])
                _ = Self.runCommand("/bin/launchctl", ["bootstrap", "gui/\(uid)", plistPath])
            } else {
                _ = Self.runCommand("/bin/launchctl", ["bootout", "gui/\(uid)/\(label)"])
            }
            Task { @MainActor [weak self] in
                self?.refreshNow(onUpdated: onUpdated)
            }
        }
    }

    func restart(id: String, onUpdated: @escaping @MainActor () -> Void) {
        guard let manifest = manifests.first(where: { $0.id == id }) else { return }
        if manifest.driver == .process {
            clearRetryBackoff(for: id)
            processErrors[id] = nil
            _ = stopManagedProcessesAsync(
                pluginID: id,
                specs: manifest.processes,
                includeResiduals: true
            ) { [weak self] finishedEpoch in
                guard let self, self.transitionEpochs[id] == finishedEpoch, !self.isQuitting else { return }
                if let latest = self.manifests.first(where: { $0.id == id }),
                   self.store.isEnabled(latest, overrides: self.overrides) {
                    self.ensureProcessesRunning(latest)
                }
                self.refreshNow(onUpdated: onUpdated)
                DispatchQueue.main.asyncAfter(deadline: .now() + 0.8) { [weak self] in
                    Task { @MainActor [weak self] in
                        guard let self, self.transitionEpochs[id] == finishedEpoch, !self.isQuitting else { return }
                        self.runProbe(onUpdated: onUpdated)
                    }
                }
            }
            return
        }

        guard let label = manifest.launchd?.label else { return }
        let uid = getuid()
        actionQueue.async { [weak self] in
            _ = Self.runCommand("/bin/launchctl", ["kickstart", "-k", "gui/\(uid)/\(label)"])
            Task { @MainActor [weak self] in
                self?.refreshNow(onUpdated: onUpdated)
            }
        }
    }

    func runNow(id: String, onUpdated: @escaping @MainActor () -> Void) {
        guard let manifest = manifests.first(where: { $0.id == id }),
              manifest.driver == .launchd,
              let spec = manifest.launchd,
              spec.allowRunNow else {
            return
        }
        if let custom = spec.runNowCommand, let exe = custom.first {
            let expandedExe = ServicePluginConfigStore.expandTilde(exe)
            let args = Array(custom.dropFirst()).map { ServicePluginConfigStore.expandTilde($0) }
            actionQueue.async { [weak self] in
                _ = Self.runCommand(expandedExe, args, timeout: 900)
                Task { @MainActor [weak self] in
                    self?.refreshNow(onUpdated: onUpdated)
                }
            }
            return
        }
        let uid = getuid()
        let label = spec.label
        actionQueue.async { [weak self] in
            _ = Self.runCommand("/bin/launchctl", ["kickstart", "-p", "gui/\(uid)/\(label)"])
            Task { @MainActor [weak self] in
                self?.refreshNow(onUpdated: onUpdated)
            }
        }
    }

    func openWebUI(id: String) {
        guard let manifest = manifests.first(where: { $0.id == id }),
              let url = manifest.resolvedWebURL else {
            return
        }
        NSWorkspace.shared.open(url)
    }

    func openLog(id: String) {
        guard let manifest = manifests.first(where: { $0.id == id }),
              let logPath = resolvedLogPath(manifest) else {
            return
        }
        let url = URL(fileURLWithPath: logPath)
        if FileManager.default.fileExists(atPath: url.path) {
            NSWorkspace.shared.open(url)
        } else {
            NSWorkspace.shared.open(url.deletingLastPathComponent())
        }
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
        let allPids = managedProcesses.values.flatMap(\.values)
            .filter(\.isRunning)
            .map(\.processIdentifier)
            .filter { $0 > 1 }
        managedProcesses.removeAll()
        stoppingPluginIDs.removeAll()
        for pid in allPids {
            EmbeddedLifecycle.terminateProcessTree(rootPid: pid, graceSeconds: 2.0)
        }
    }

    // MARK: - Managed Process Supervision

    private func advanceEpoch(for pluginID: String) -> UInt64 {
        let next = (transitionEpochs[pluginID] ?? 0) + 1
        transitionEpochs[pluginID] = next
        return next
    }

    private func clearRetryBackoff(for pluginID: String) {
        for key in retryAfter.keys where key.hasPrefix("\(pluginID):") {
            retryAfter.removeValue(forKey: key)
        }
        for key in rapidExitStrikes.keys where key.hasPrefix("\(pluginID):") {
            rapidExitStrikes.removeValue(forKey: key)
        }
    }

    private func allOwnedManagedRootPIDs() -> Set<pid_t> {
        Set(
            managedProcesses.values
                .flatMap(\.values)
                .filter(\.isRunning)
                .map(\.processIdentifier)
                .filter { $0 > 1 }
        )
    }

    /// Reaps `PPID == 1` orphaned processes left behind by a previous crashed or `SIGKILL`ed
    /// `OPL Fleet Bridge` instance before spawning fresh managed children (`SM-R1`, `SM-R3`, `SE-R2`).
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
            guard !orphans.isEmpty else { continue }
            reapResidualsThenEnsureRunning(pluginID: manifest.id, targetPids: orphans)
        }
    }

    private func reapResidualsThenEnsureRunning(pluginID: String, targetPids: [pid_t]) {
        guard !targetPids.isEmpty else { return }
        let epoch = advanceEpoch(for: pluginID)
        stoppingPluginIDs.insert(pluginID)
        for pid in targetPids {
            _ = kill(pid, SIGTERM)
        }
        actionQueue.async { [weak self] in
            for pid in targetPids {
                EmbeddedLifecycle.terminateProcessTree(rootPid: pid, graceSeconds: 2.0)
            }
            Task { @MainActor [weak self] in
                guard let self, self.transitionEpochs[pluginID] == epoch else { return }
                self.stoppingPluginIDs.remove(pluginID)
                guard !self.isQuitting,
                      let current = self.manifests.first(where: { $0.id == pluginID }),
                      self.store.isEnabled(current, overrides: self.overrides) else {
                    return
                }
                self.ensureProcessesRunning(current)
                self.runProbe {}
            }
        }
    }

    private func ensureProcessesRunning(_ manifest: ServicePluginManifest) {
        guard !stoppingPluginIDs.contains(manifest.id) else { return }
        var current = managedProcesses[manifest.id] ?? [:]
        let now = Date()
        let home = NSHomeDirectory()
        for spec in manifest.processes {
            if let existing = current[spec.name], existing.isRunning {
                continue
            }
            let retryKey = "\(manifest.id):\(spec.name)"
            if let waitUntil = retryAfter[retryKey], waitUntil > now {
                continue
            }

            // Continuous self-healing: before spawning/retrying a missing child, always reap any
            // reparented `PPID == 1` orphan matching `spec` (covers hot-upgrade 0.6s overlap),
            // and after 2 consecutive rapid crashes (<12s uptime, e.g. port already in use),
            // escalate to reaping any unowned duplicate matching `(executable, arguments)`.
            let forceAllUnowned = (rapidExitStrikes[retryKey] ?? 0) >= 2
            let ownedRoots = allOwnedManagedRootPIDs()
                .union(current.values.filter(\.isRunning).map(\.processIdentifier).filter { $0 > 1 })
            let blockingResiduals = ServicePluginProcessReaper.matchingResidualPIDs(
                for: [spec],
                home: home,
                ownedRootPIDs: ownedRoots,
                requireOrphanedParent: !forceAllUnowned
            )
            if !blockingResiduals.isEmpty {
                rapidExitStrikes[retryKey] = 0
                managedProcesses[manifest.id] = current
                processErrors[manifest.id] = "正在自动清理残留冲突进程（\(blockingResiduals.map(String.init).joined(separator: ","))）"
                reapResidualsThenEnsureRunning(pluginID: manifest.id, targetPids: blockingResiduals)
                return
            }

            let proc = Process()
            let exePath = ServicePluginConfigStore.expandTilde(spec.executable)
            proc.executableURL = URL(fileURLWithPath: exePath)
            proc.arguments = spec.arguments.map { ServicePluginConfigStore.expandTilde($0) }
            if let wd = spec.workingDirectory, !wd.isEmpty {
                proc.currentDirectoryURL = URL(fileURLWithPath: ServicePluginConfigStore.expandTilde(wd), isDirectory: true)
            }
            var env = ProcessInfo.processInfo.environment
            env["PATH"] = "\(home)/.local/bin:/opt/homebrew/bin:/usr/local/bin:/usr/bin:/bin:\(env["PATH"] ?? "")"
            for (k, v) in spec.environment {
                env[k] = ServicePluginConfigStore.expandTilde(v, home: home)
            }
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
                if errHandle !== outHandle {
                    try? errHandle?.close()
                }
                let code = terminated.terminationStatus
                Task { @MainActor [weak self] in
                    guard let self else { return }
                    guard self.managedProcesses[pluginID]?[procName] === terminated else { return }
                    self.managedProcesses[pluginID]?.removeValue(forKey: procName)
                    let uptime = Date().timeIntervalSince(self.startedAtByKey[retryKey] ?? launchTime)
                    if code != 0 && uptime < 12.0 {
                        self.rapidExitStrikes[retryKey] = (self.rapidExitStrikes[retryKey] ?? 0) + 1
                    } else {
                        self.rapidExitStrikes[retryKey] = 0
                    }
                    if !self.isQuitting,
                       !self.stoppingPluginIDs.contains(pluginID),
                       self.store.isEnabled(manifest, overrides: self.overrides) {
                        self.retryAfter["\(pluginID):\(procName)"] = Date().addingTimeInterval(delay)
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
                if errHandle !== outHandle {
                    try? errHandle?.close()
                }
                retryAfter[retryKey] = Date().addingTimeInterval(max(delay, 5.0))
                processErrors[manifest.id] = "\(spec.name) 启动失败: \(error.localizedDescription)"
            }
        }
        managedProcesses[manifest.id] = current
    }

    /// Stops all owned processes (and, when `includeResiduals` is `true`, any residual/orphaned
    /// processes matching `specs`) off `@MainActor`, gating `stoppingPluginIDs` until target trees
    /// are confirmed terminated (`SM-R1`, `SM-R3`, `SE-R2`).
    @discardableResult
    private func stopManagedProcessesAsync(
        pluginID: String,
        specs: [ServicePluginProcessSpec],
        includeResiduals: Bool = false,
        onCompleted: (@MainActor (UInt64) -> Void)? = nil
    ) -> UInt64 {
        let epoch = advanceEpoch(for: pluginID)
        let ownedMap = managedProcesses.removeValue(forKey: pluginID) ?? [:]
        let ownedPids = ownedMap.values.filter(\.isRunning).map(\.processIdentifier).filter { $0 > 1 }
        let otherOwnedRoots = allOwnedManagedRootPIDs()
        let residualPids: [pid_t]
        if includeResiduals && !specs.isEmpty {
            residualPids = ServicePluginProcessReaper.matchingResidualPIDs(
                for: specs,
                ownedRootPIDs: otherOwnedRoots.union(ownedPids),
                requireOrphanedParent: false
            )
        } else {
            residualPids = []
        }
        let targetPids = Array(Set(ownedPids + residualPids)).sorted()
        guard !targetPids.isEmpty else {
            stoppingPluginIDs.remove(pluginID)
            if let onCompleted {
                onCompleted(epoch)
            }
            return epoch
        }

        stoppingPluginIDs.insert(pluginID)
        for pid in targetPids {
            _ = kill(pid, SIGTERM)
        }
        actionQueue.async { [weak self] in
            for pid in targetPids {
                EmbeddedLifecycle.terminateProcessTree(rootPid: pid, graceSeconds: 2.0)
            }
            Task { @MainActor [weak self] in
                guard let self else { return }
                if self.transitionEpochs[pluginID] == epoch {
                    self.stoppingPluginIDs.remove(pluginID)
                }
                onCompleted?(epoch)
            }
        }
        return epoch
    }

    private func openAppendLog(_ rawPath: String?) -> FileHandle? {
        guard let rawPath, !rawPath.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty else {
            return nil
        }
        let expanded = ServicePluginConfigStore.expandTilde(rawPath)
        let url = URL(fileURLWithPath: expanded)
        EmbeddedLifecycle.rotateLogFileIfNeeded(at: url.path, maxBytes: 10 * 1024 * 1024, permissions: 0o644)
        guard let handle = try? FileHandle(forWritingTo: url) else {
            return nil
        }
        _ = try? handle.seekToEnd()
        return handle
    }

    private func currentManagedPids(for pluginID: String) -> [Int32] {
        guard let map = managedProcesses[pluginID] else { return [] }
        return map.values.filter(\.isRunning).map(\.processIdentifier).sorted()
    }

    private func resolvedLogPath(_ manifest: ServicePluginManifest) -> String? {
        let raw = manifest.logPath ?? manifest.processes.first?.logPath
        guard let raw, !raw.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty else { return nil }
        return ServicePluginConfigStore.expandTilde(raw)
    }

    // MARK: - Background Probes

    private func runProbe(onUpdated: @escaping @MainActor () -> Void) {
        guard !probeInFlight else { return }
        probeInFlight = true
        lastProbeAt = Date()

        let manifestsCopy = manifests
        let overridesCopy = overrides
        let managedPidsByID: [String: [Int32]] = Dictionary(
            uniqueKeysWithValues: manifestsCopy.map { ($0.id, currentManagedPids(for: $0.id)) }
        )
        let errorsCopy = processErrors
        let storeCopy = store
        let homeDir = NSHomeDirectory()

        probeQueue.async { [weak self] in
            let launchctlMap = Self.readLaunchctlMap()
            let now = Date()
            var nextStatuses: [ServicePluginRuntimeStatus] = []
            for manifest in manifestsCopy {
                let enabled = storeCopy.isEnabled(manifest, overrides: overridesCopy)
                let pids = managedPidsByID[manifest.id] ?? []
                let err = errorsCopy[manifest.id]
                let outcome = Self.evaluateManifest(
                    manifest,
                    enabled: enabled,
                    managedPids: pids,
                    managedError: err,
                    launchctlMap: launchctlMap,
                    homeDir: homeDir,
                    now: now
                )
                let canRestart = manifest.driver == .process || manifest.launchd?.kind != "scheduled"
                let canRunNow = manifest.driver == .launchd && (manifest.launchd?.allowRunNow ?? false)
                let logPath = (manifest.logPath ?? manifest.processes.first?.logPath)
                    .map { ServicePluginConfigStore.expandTilde($0, home: homeDir) }
                nextStatuses.append(ServicePluginRuntimeStatus(
                    id: manifest.id,
                    title: manifest.title,
                    summary: manifest.summary,
                    category: manifest.category,
                    symbol: manifest.resolvedSymbol,
                    driver: manifest.driver,
                    enabled: enabled,
                    state: outcome.state,
                    detail: outcome.detail,
                    pids: outcome.pids,
                    logPath: logPath,
                    webURL: manifest.resolvedWebURLString,
                    webLabel: manifest.resolvedWebLabel,
                    canRestart: canRestart,
                    canRunNow: canRunNow,
                    updatedAt: now
                ))
            }

            let snapshot = ServicePluginSnapshot(
                updatedAt: now,
                bridgePid: getpid(),
                plugins: nextStatuses
            )
            try? storeCopy.writeStatusSnapshot(snapshot)

            Task { @MainActor [weak self] in
                guard let self else { return }
                self.probeInFlight = false
                self.statuses = nextStatuses
                onUpdated()
            }
        }
    }

    private func persistSnapshot(_ list: [ServicePluginRuntimeStatus]) {
        let snapshot = ServicePluginSnapshot(bridgePid: getpid(), plugins: list)
        try? store.writeStatusSnapshot(snapshot)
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
        if !enabled {
            return ProbeOutcome(state: .stopped, detail: "已停用", pids: [])
        }

        if manifest.driver == .process {
            let expectedCount = manifest.processes.count
            if managedPids.count < expectedCount {
                let detail = managedError ?? "进程未全部就绪（\(managedPids.count)/\(expectedCount)）"
                return ProbeOutcome(state: .failed, detail: detail, pids: managedPids)
            }
            if let health = manifest.health {
                switch health.type {
                case "tcp":
                    return probeTCP(health, fallbackPids: managedPids)
                case "http":
                    return probeHTTP(health, fallbackPids: managedPids)
                default:
                    break
                }
            }
            let pidText = managedPids.map { "PID \($0)" }.joined(separator: ", ")
            return ProbeOutcome(state: .healthy, detail: pidText.isEmpty ? "运行中" : pidText, pids: managedPids)
        }

        guard let launchd = manifest.launchd else {
            return ProbeOutcome(state: .failed, detail: "缺少 launchd 配置", pids: [])
        }
        let lcEntry = launchctlMap[launchd.label]
        let isScheduled = launchd.kind == "scheduled" || manifest.category == .scheduled

        if lcEntry == nil {
            return ProbeOutcome(state: .failed, detail: "未加载（launchd）", pids: [])
        }

        let livePids = lcEntry?.pid.map { [$0] } ?? []
        if let health = manifest.health {
            switch health.type {
            case "http":
                let httpOutcome = probeHTTP(health, fallbackPids: livePids)
                if httpOutcome.state == .healthy {
                    return httpOutcome
                }
                if lcEntry?.pid != nil {
                    return ProbeOutcome(state: .degraded, detail: httpOutcome.detail, pids: livePids)
                }
                return httpOutcome
            case "tcp":
                let tcpOutcome = probeTCP(health, fallbackPids: livePids)
                if tcpOutcome.state == .healthy {
                    return tcpOutcome
                }
                return tcpOutcome
            case "receipt":
                return probeReceipt(health, launchdEntry: lcEntry, homeDir: homeDir, now: now)
            default:
                break
            }
        }

        if isScheduled {
            let exitCode = lcEntry?.exitCode ?? 0
            if exitCode == 0 {
                return ProbeOutcome(state: .healthy, detail: "最近退出 0", pids: livePids)
            }
            return ProbeOutcome(state: .failed, detail: "最近退出码 \(exitCode)", pids: livePids)
        }

        if let pid = lcEntry?.pid {
            return ProbeOutcome(state: .healthy, detail: "PID \(pid)", pids: [pid])
        }
        return ProbeOutcome(state: .failed, detail: "未运行（exit=\(lcEntry?.exitCode.map(String.init) ?? "-")）", pids: [])
    }

    private nonisolated static func probeTCP(_ health: ServicePluginHealthSpec, fallbackPids: [Int32]) -> ProbeOutcome {
        let timeoutMs = max(200, min(5_000, Int((health.timeoutSeconds ?? 1.5) * 1000)))
        var endpoints = health.endpoints ?? []
        if endpoints.isEmpty, let host = health.host, let port = health.port {
            endpoints = [ServicePluginEndpoint(host: host, port: port, label: nil)]
        }
        guard !endpoints.isEmpty else {
            return ProbeOutcome(state: .healthy, detail: "进程运行中", pids: fallbackPids)
        }
        var okLabels: [String] = []
        var failLabels: [String] = []
        for ep in endpoints {
            let tag = ep.label ?? ":\(ep.port)"
            if canConnectTCP(host: ep.host, port: ep.port, timeoutMs: timeoutMs) {
                okLabels.append(tag)
            } else {
                failLabels.append(tag)
            }
        }
        if failLabels.isEmpty {
            return ProbeOutcome(state: .healthy, detail: "\(okLabels.joined(separator: " / ")) 就绪", pids: fallbackPids)
        }
        if !okLabels.isEmpty {
            return ProbeOutcome(
                state: .degraded,
                detail: "\(okLabels.joined(separator: "/")) 正常 · \(failLabels.joined(separator: "/")) 不通",
                pids: fallbackPids
            )
        }
        return ProbeOutcome(
            state: .failed,
            detail: "\(failLabels.joined(separator: " / ")) 端口不可达",
            pids: fallbackPids
        )
    }

    private nonisolated static func probeHTTP(_ health: ServicePluginHealthSpec, fallbackPids: [Int32]) -> ProbeOutcome {
        guard let rawURL = health.url, let url = URL(string: rawURL) else {
            return ProbeOutcome(state: .failed, detail: "无效健康检查 URL", pids: fallbackPids)
        }
        let timeout = max(0.5, min(5.0, health.timeoutSeconds ?? 2.0))
        var request = URLRequest(url: url, cachePolicy: .reloadIgnoringLocalCacheData, timeoutInterval: timeout)
        request.httpMethod = "GET"

        let box = HttpProbeResultBox()
        let semaphore = DispatchSemaphore(value: 0)
        let config = URLSessionConfiguration.ephemeral
        config.connectionProxyDictionary = [:]
        config.timeoutIntervalForRequest = timeout
        config.timeoutIntervalForResource = timeout
        let session = URLSession(configuration: config)
        session.dataTask(with: request) { _, response, error in
            if let http = response as? HTTPURLResponse {
                box.statusCode = http.statusCode
            } else if let error {
                box.errorDescription = error.localizedDescription
            }
            semaphore.signal()
        }.resume()
        _ = semaphore.wait(timeout: .now() + timeout + 0.3)
        session.finishTasksAndInvalidate()

        if let code = box.statusCode, (200..<400).contains(code) {
            let pidNote = fallbackPids.first.map { "PID \($0) · " } ?? ""
            return ProbeOutcome(state: .healthy, detail: "\(pidNote)HTTP \(code)", pids: fallbackPids)
        }
        let reason = box.statusCode.map { "HTTP \($0)" } ?? (box.errorDescription ?? "请求超时")
        return ProbeOutcome(state: .failed, detail: reason, pids: fallbackPids)
    }

    private nonisolated static func probeReceipt(
        _ health: ServicePluginHealthSpec,
        launchdEntry: LaunchctlEntry?,
        homeDir: String,
        now: Date
    ) -> ProbeOutcome {
        let livePids = launchdEntry?.pid.map { [$0] } ?? []
        guard let rawPath = health.receiptPath else {
            let exitCode = launchdEntry?.exitCode ?? 0
            return ProbeOutcome(
                state: exitCode == 0 ? .healthy : .failed,
                detail: "exit=\(exitCode)",
                pids: livePids
            )
        }
        let path = ServicePluginConfigStore.expandTilde(rawPath, home: homeDir)
        guard let data = try? Data(contentsOf: URL(fileURLWithPath: path)),
              let obj = (try? JSONSerialization.jsonObject(with: data)) as? [String: Any] else {
            return ProbeOutcome(state: .failed, detail: "缺少运行回执", pids: livePids)
        }

        let statusText = (obj["status"] as? String) ?? (obj["state"] as? String) ?? ""
        let lower = statusText.lowercased()
        let updatedRaw = (obj["finished_at"] as? String) ?? (obj["updated_at"] as? String)
        let ageHours = updatedRaw.flatMap { parseISO8601Date($0) }.map { now.timeIntervalSince($0) / 3600.0 }
        let staleLimit = health.staleHours ?? 30.0
        let ageTag = ageHours.map { String(format: "%.1fh前", max(0, $0)) } ?? ""

        if ["ok", "completed", "succeeded", "current"].contains(lower) {
            if let ageHours, ageHours > staleLimit {
                return ProbeOutcome(state: .degraded, detail: "回执陈旧（\(ageTag)）", pids: livePids)
            }
            let summary = (obj["summary"] as? String)?.trimmingCharacters(in: .whitespacesAndNewlines)
            if let summary, !summary.isEmpty {
                let shortSummary = summary.count > 44 ? String(summary.prefix(44)) + "…" : summary
                return ProbeOutcome(state: .healthy, detail: ageTag.isEmpty ? shortSummary : "\(ageTag) · \(shortSummary)", pids: livePids)
            }
            return ProbeOutcome(state: .healthy, detail: ageTag.isEmpty ? statusText : "\(statusText)（\(ageTag)）", pids: livePids)
        }
        if lower == "degraded" {
            return ProbeOutcome(state: .degraded, detail: (obj["summary"] as? String) ?? "降级", pids: livePids)
        }
        return ProbeOutcome(
            state: .failed,
            detail: (obj["summary"] as? String) ?? "异常（\(statusText.isEmpty ? "unknown" : statusText)）",
            pids: livePids
        )
    }

    private nonisolated static func parseISO8601Date(_ value: String) -> Date? {
        let withFrac = ISO8601DateFormatter()
        withFrac.formatOptions = [.withInternetDateTime, .withFractionalSeconds]
        if let d = withFrac.date(from: value) { return d }
        let plain = ISO8601DateFormatter()
        plain.formatOptions = [.withInternetDateTime]
        return plain.date(from: value)
    }

    private nonisolated static func canConnectTCP(host: String, port: Int, timeoutMs: Int) -> Bool {
        var hints = addrinfo()
        hints.ai_family = AF_UNSPEC
        hints.ai_socktype = SOCK_STREAM
        var res: UnsafeMutablePointer<addrinfo>?
        let status = getaddrinfo(host, String(port), &hints, &res)
        guard status == 0, let first = res else { return false }
        defer { freeaddrinfo(res) }

        var ptr: UnsafeMutablePointer<addrinfo>? = first
        while let info = ptr {
            let fd = Darwin.socket(info.pointee.ai_family, info.pointee.ai_socktype, info.pointee.ai_protocol)
            if fd >= 0 {
                let flags = fcntl(fd, F_GETFL, 0)
                _ = fcntl(fd, F_SETFL, flags | O_NONBLOCK)
                let rc = Darwin.connect(fd, info.pointee.ai_addr, info.pointee.ai_addrlen)
                if rc == 0 {
                    Darwin.close(fd)
                    return true
                }
                if errno == EINPROGRESS {
                    var pfd = pollfd(fd: fd, events: Int16(POLLOUT), revents: 0)
                    let pollRc = Darwin.poll(&pfd, 1, Int32(timeoutMs))
                    if pollRc > 0 && (pfd.revents & Int16(POLLOUT)) != 0 {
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
        guard let result = EmbeddedLifecycle.captureProcessOutput(
            URL(fileURLWithPath: "/bin/launchctl"),
            arguments: ["list"],
            timeoutSeconds: 10.0
        ), result.terminationStatus == 0 else {
            return [:]
        }
        var out: [String: LaunchctlEntry] = [:]
        for line in result.stdout.split(separator: "\n").dropFirst() {
            let parts = line.split(separator: "\t", omittingEmptySubsequences: false)
            guard parts.count == 3 else { continue }
            let pid = Int32(parts[0])
            let exitCode = Int32(parts[1])
            let label = String(parts[2])
            out[label] = LaunchctlEntry(pid: pid, exitCode: exitCode)
        }
        return out
    }

    @discardableResult
    private nonisolated static func runCommand(_ executable: String, _ arguments: [String], timeout: TimeInterval = 15) -> Int32 {
        guard let result = EmbeddedLifecycle.captureProcessOutput(
            URL(fileURLWithPath: executable),
            arguments: arguments,
            timeoutSeconds: timeout
        ) else {
            return -1
        }
        return result.terminationStatus
    }
}
