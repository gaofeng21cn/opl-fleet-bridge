#if os(macOS)
import Darwin
import Foundation

public enum FleetBridgeDesiredPhase: String, Codable, Sendable, Equatable {
    case active = "active"
    case updating = "updating"
    case stoppedByUser = "stopped_by_user"
}

public struct FleetBridgeLifecycleRecord: Codable, Sendable, Equatable {
    public static let currentSchema = "opl.fleet.bridge.lifecycle.v1"

    public var schema: String
    public var phase: FleetBridgeDesiredPhase
    public var epoch: UInt64
    public var ownerPid: Int32?
    public var bundlePath: String
    public var appVersion: String?
    public var appBuild: String?
    public var activeSince: Date?
    public var updatingExpiresAt: Date?
    public var restartAttempts: Int
    public var nextAllowedRestartAt: Date?
    public var lastRecoveryAt: Date?
    public var updatedAt: Date

    public init(
        schema: String = FleetBridgeLifecycleRecord.currentSchema,
        phase: FleetBridgeDesiredPhase,
        epoch: UInt64,
        ownerPid: Int32? = nil,
        bundlePath: String = FleetBridgeRuntime.installedBundlePath,
        appVersion: String? = nil,
        appBuild: String? = nil,
        activeSince: Date? = nil,
        updatingExpiresAt: Date? = nil,
        restartAttempts: Int = 0,
        nextAllowedRestartAt: Date? = nil,
        lastRecoveryAt: Date? = nil,
        updatedAt: Date = Date()
    ) {
        self.schema = schema
        self.phase = phase
        self.epoch = epoch
        self.ownerPid = ownerPid
        self.bundlePath = bundlePath
        self.appVersion = appVersion
        self.appBuild = appBuild
        self.activeSince = activeSince
        self.updatingExpiresAt = updatingExpiresAt
        self.restartAttempts = restartAttempts
        self.nextAllowedRestartAt = nextAllowedRestartAt
        self.lastRecoveryAt = lastRecoveryAt
        self.updatedAt = updatedAt
    }
}

public enum FleetBridgeLifecycleMutationError: Error, Sendable, Equatable {
    case lockBusy
    case lockOpenFailed(Int32)
    case staleEpoch(expected: UInt64, actual: UInt64)
    case phaseMismatch(FleetBridgeDesiredPhase)
    case ownerMismatch(expected: Int32, actual: Int32?)
    case atomicWriteFailed(Int32)
}

public enum FleetBridgeGuardianEvaluation: Sendable, Equatable {
    case singleFlightLocked
    case uninitialized
    case stoppedByUser
    case deferredUpdating(expiresAt: Date)
    case healthy(pid: Int32)
    case throttled(until: Date, attempt: Int)
    case recovered(pid: Int32, attempt: Int)
    case launchFailed(attempt: Int)
}

public struct FleetBridgeSelfGuardian: Sendable {
    public static let guardianLabel = "io.github.gaofeng21cn.opl-fleet-bridge.guardian"
    public static let guardianCheckFlag = "--guardian-check"
    public static let markUpdatingFlag = "--mark-updating"
    public static let guardianIntervalSeconds = 10
    public static let backoffBaseSeconds: [TimeInterval] = [2, 5, 10, 20, 30]
    public static let stableResetInterval: TimeInterval = 60
    public static let defaultUpdatingLeaseSeconds: TimeInterval = 90
    public static let maxGuardianLogBytes: UInt64 = 2 * 1024 * 1024

    public let baseDirectoryURL: URL

    public init(baseDirectoryURL: URL = FleetBridgeBus.defaultBaseDirectoryURL()) {
        self.baseDirectoryURL = baseDirectoryURL
    }

    public init(bus: FleetBridgeBus) {
        self.baseDirectoryURL = bus.baseDirectoryURL
    }

    public var lifecycleFileURL: URL {
        baseDirectoryURL.appendingPathComponent("lifecycle-state.json", isDirectory: false)
    }

    public var stateLockFileURL: URL {
        baseDirectoryURL.appendingPathComponent("lifecycle.lock", isDirectory: false)
    }

    public var singleFlightLockFileURL: URL {
        baseDirectoryURL.appendingPathComponent("guardian.lock", isDirectory: false)
    }

    public var hotUpgradeRelaunchLockFileURL: URL {
        baseDirectoryURL.appendingPathComponent("hot-upgrade-relaunch.lock", isDirectory: false)
    }

    public func tryAcquireHotUpgradeRelaunchLock(
        bundlePath: String = FleetBridgeRuntime.installedBundlePath,
        leaseDuration: TimeInterval = 30.0,
        now: Date = Date()
    ) -> Int32? {
        do {
            try ensurePrivateBaseDirectory()
        } catch {
            return nil
        }
        let fd = Darwin.open(hotUpgradeRelaunchLockFileURL.path, O_CREAT | O_RDWR, S_IRUSR | S_IWUSR)
        guard fd >= 0 else { return nil }
        if flock(fd, LOCK_EX | LOCK_NB) != 0 {
            _ = Darwin.close(fd)
            return nil
        }
        do {
            _ = try markUpdating(bundlePath: bundlePath, leaseDuration: leaseDuration, now: now)
            return fd
        } catch {
            _ = flock(fd, LOCK_UN)
            _ = Darwin.close(fd)
            return nil
        }
    }

    public var guardianLogFileURL: URL {
        baseDirectoryURL.appendingPathComponent("guardian.log", isDirectory: false)
    }

    public static func guardianLaunchAgentPlistURL(homeDirectory: String = NSHomeDirectory()) -> URL {
        URL(fileURLWithPath: homeDirectory, isDirectory: true)
            .appendingPathComponent("Library/LaunchAgents/\(guardianLabel).plist", isDirectory: false)
    }

    // MARK: - Jittered Exponential Backoff (SE-R4)

    public static func backoffDelay(
        forAttempt attempt: Int,
        jitterFactor: Double = Double.random(in: 0.75...1.0)
    ) -> TimeInterval {
        let index = min(max(attempt - 1, 0), backoffBaseSeconds.count - 1)
        let clampedJitter = min(max(jitterFactor, 0.75), 1.0)
        return backoffBaseSeconds[index] * clampedJitter
    }

    // MARK: - Hot Disk-Bundle Upgrade Convergence Policy

    public static func readOnDiskBundleBuild(bundlePath: String = FleetBridgeRuntime.installedBundlePath) -> String? {
        let plistURL = URL(fileURLWithPath: bundlePath, isDirectory: true)
            .appendingPathComponent("Contents/Info.plist", isDirectory: false)
        guard let data = try? Data(contentsOf: plistURL),
              let plist = try? PropertyListSerialization.propertyList(from: data, options: [], format: nil) as? [String: Any],
              let build = (plist["CFBundleVersion"] as? String)?.trimmingCharacters(in: .whitespacesAndNewlines),
              !build.isEmpty
        else {
            return nil
        }
        return build
    }

    public static func shouldSelfRelaunchForUpdatedDiskBundle(
        bundlePath: String,
        runningBuild: String?,
        onDiskBuild: String?,
        onDiskExecutableExists: Bool,
        isQuitting: Bool,
        isPopoverShown: Bool,
        isMatrixWindowOpen: Bool,
        isConsoleWindowOpen: Bool = false,
        activeJobCount: Int
    ) -> Bool {
        guard bundlePath == FleetBridgeRuntime.installedBundlePath,
              !isQuitting,
              !isPopoverShown,
              !isMatrixWindowOpen,
              !isConsoleWindowOpen,
              activeJobCount == 0,
              onDiskExecutableExists,
              let running = runningBuild?.trimmingCharacters(in: .whitespacesAndNewlines), !running.isEmpty,
              let disk = onDiskBuild?.trimmingCharacters(in: .whitespacesAndNewlines), !disk.isEmpty
        else {
            return false
        }
        return disk != running
    }

    // MARK: - Explicit State Machine Transitions (SM-R1 & SM-R2)

    public func readRecord() -> FleetBridgeLifecycleRecord? {
        try? withFileLock(at: stateLockFileURL, blocking: true) {
            readRecordUnlocked()
        }
    }

    @discardableResult
    public func beginActiveSession(
        pid: Int32,
        bundlePath: String = FleetBridgeRuntime.installedBundlePath,
        appVersion: String? = nil,
        appBuild: String? = nil,
        now: Date = Date()
    ) throws -> FleetBridgeLifecycleRecord {
        try withFileLock(at: stateLockFileURL, blocking: true) {
            let current = readRecordUnlocked()
            let nextEpoch = (current?.epoch ?? 0) + 1
            // Preserve crash-loop backoff counters unless starting fresh from user-stopped/nil state
            // or previous active session had already achieved stable uptime.
            let preserveBackoff: Bool
            if let current {
                switch current.phase {
                case .stoppedByUser:
                    preserveBackoff = false
                case .active, .updating:
                    if let activeSince = current.activeSince,
                       now.timeIntervalSince(activeSince) >= Self.stableResetInterval {
                        preserveBackoff = false
                    } else {
                        preserveBackoff = current.restartAttempts > 0
                    }
                }
            } else {
                preserveBackoff = false
            }

            let next = FleetBridgeLifecycleRecord(
                phase: .active,
                epoch: nextEpoch,
                ownerPid: pid,
                bundlePath: bundlePath,
                appVersion: appVersion,
                appBuild: appBuild,
                activeSince: now,
                updatingExpiresAt: nil,
                restartAttempts: preserveBackoff ? (current?.restartAttempts ?? 0) : 0,
                nextAllowedRestartAt: preserveBackoff ? current?.nextAllowedRestartAt : nil,
                lastRecoveryAt: current?.lastRecoveryAt,
                updatedAt: now
            )
            try writeRecordUnlocked(next)
            return next
        }
    }

    @discardableResult
    public func heartbeatActive(
        pid: Int32,
        expectedEpoch: UInt64,
        now: Date = Date()
    ) throws -> FleetBridgeLifecycleRecord {
        try withFileLock(at: stateLockFileURL, blocking: true) {
            guard var current = readRecordUnlocked() else {
                throw FleetBridgeLifecycleMutationError.phaseMismatch(.stoppedByUser)
            }
            guard current.epoch == expectedEpoch else {
                throw FleetBridgeLifecycleMutationError.staleEpoch(expected: expectedEpoch, actual: current.epoch)
            }
            guard current.phase == .active else {
                throw FleetBridgeLifecycleMutationError.phaseMismatch(current.phase)
            }
            guard current.ownerPid == pid else {
                throw FleetBridgeLifecycleMutationError.ownerMismatch(expected: pid, actual: current.ownerPid)
            }
            let activeStart = current.activeSince ?? current.updatedAt
            if now.timeIntervalSince(activeStart) >= Self.stableResetInterval,
               current.restartAttempts > 0 || current.nextAllowedRestartAt != nil {
                current.restartAttempts = 0
                current.nextAllowedRestartAt = nil
            }
            current.updatedAt = now
            try writeRecordUnlocked(current)
            return current
        }
    }

    @discardableResult
    public func recordStoppedByUser(
        expectedEpoch: UInt64? = nil,
        expectedPid: Int32? = nil,
        now: Date = Date()
    ) throws -> FleetBridgeLifecycleRecord {
        try withFileLock(at: stateLockFileURL, blocking: true) {
            let current = readRecordUnlocked()
            if let expectedEpoch, let current, expectedEpoch < current.epoch {
                throw FleetBridgeLifecycleMutationError.staleEpoch(expected: expectedEpoch, actual: current.epoch)
            }
            if let expectedPid, let current, current.phase == .active,
               let actualPid = current.ownerPid, actualPid != expectedPid,
               let expectedEpoch, expectedEpoch != current.epoch {
                throw FleetBridgeLifecycleMutationError.ownerMismatch(expected: expectedPid, actual: actualPid)
            }
            let next = FleetBridgeLifecycleRecord(
                phase: .stoppedByUser,
                epoch: (current?.epoch ?? 0) + 1,
                ownerPid: nil,
                bundlePath: current?.bundlePath ?? FleetBridgeRuntime.installedBundlePath,
                appVersion: current?.appVersion,
                appBuild: current?.appBuild,
                activeSince: nil,
                updatingExpiresAt: nil,
                restartAttempts: 0,
                nextAllowedRestartAt: nil,
                lastRecoveryAt: current?.lastRecoveryAt,
                updatedAt: now
            )
            try writeRecordUnlocked(next)
            return next
        }
    }

    @discardableResult
    public func markUpdating(
        bundlePath: String = FleetBridgeRuntime.installedBundlePath,
        leaseDuration: TimeInterval = FleetBridgeSelfGuardian.defaultUpdatingLeaseSeconds,
        now: Date = Date()
    ) throws -> FleetBridgeLifecycleRecord {
        try withFileLock(at: stateLockFileURL, blocking: true) {
            let current = readRecordUnlocked()
            let boundedLease = max(5.0, min(leaseDuration, 600.0))
            let next = FleetBridgeLifecycleRecord(
                phase: .updating,
                epoch: (current?.epoch ?? 0) + 1,
                ownerPid: nil,
                bundlePath: current?.bundlePath ?? bundlePath,
                appVersion: current?.appVersion,
                appBuild: current?.appBuild,
                activeSince: nil,
                updatingExpiresAt: now.addingTimeInterval(boundedLease),
                restartAttempts: 0,
                nextAllowedRestartAt: nil,
                lastRecoveryAt: current?.lastRecoveryAt,
                updatedAt: now
            )
            try writeRecordUnlocked(next)
            return next
        }
    }

    // MARK: - Guardian Evaluation & Self-Healing (SM-R3, SE-R2, SE-R4, SE-R5)

    public func evaluateAndHeal(
        now: Date = Date(),
        jitterFactor: Double = Double.random(in: 0.75...1.0),
        findRunningBridgePid: ((String) -> Int32?)? = nil,
        launcher: ((String) -> Int32?)? = nil
    ) -> FleetBridgeGuardianEvaluation {
        do {
            return try withFileLock(at: singleFlightLockFileURL, blocking: false) {
                try evaluateAndHealUnderSingleFlight(
                    now: now,
                    jitterFactor: jitterFactor,
                    findRunningBridgePid: findRunningBridgePid ?? Self.findLiveMainBridgeProcess(bundlePath:),
                    launcher: launcher ?? Self.launchBridgeAndConfirmPid(bundlePath:)
                )
            }
        } catch FleetBridgeLifecycleMutationError.lockBusy {
            return .singleFlightLocked
        } catch {
            appendLog("guardian evaluation error: \(error)")
            return .singleFlightLocked
        }
    }

    private func evaluateAndHealUnderSingleFlight(
        now: Date,
        jitterFactor: Double,
        findRunningBridgePid: (String) -> Int32?,
        launcher: (String) -> Int32?
    ) throws -> FleetBridgeGuardianEvaluation {
        let initialSnapshot: (
            evaluation: FleetBridgeGuardianEvaluation?,
            bundlePath: String,
            attempt: Int,
            delay: TimeInterval,
            initialEpoch: UInt64
        ) = try withFileLock(at: stateLockFileURL, blocking: true) {
            guard var record = readRecordUnlocked() else {
                return (.uninitialized, "", 0, 0, 0)
            }
            switch record.phase {
            case .stoppedByUser:
                return (.stoppedByUser, record.bundlePath, 0, 0, record.epoch)
            case .updating:
                if let expiresAt = record.updatingExpiresAt, now < expiresAt {
                    return (.deferredUpdating(expiresAt: expiresAt), record.bundlePath, 0, 0, record.epoch)
                }
            case .active:
                break
            }

            let targetBundle = record.bundlePath.isEmpty ? FleetBridgeRuntime.installedBundlePath : record.bundlePath
            if let livePid = resolveLiveBridgePid(recordedPid: record.ownerPid, bundlePath: targetBundle, finder: findRunningBridgePid) {
                var dirty = false
                if record.phase != .active {
                    record.phase = .active
                    record.updatingExpiresAt = nil
                    dirty = true
                }
                if record.ownerPid != livePid {
                    record.ownerPid = livePid
                    if record.activeSince == nil { record.activeSince = now }
                    dirty = true
                }
                if let activeSince = record.activeSince,
                   now.timeIntervalSince(activeSince) >= Self.stableResetInterval,
                   record.restartAttempts > 0 || record.nextAllowedRestartAt != nil {
                    record.restartAttempts = 0
                    record.nextAllowedRestartAt = nil
                    dirty = true
                }
                if dirty {
                    record.updatedAt = now
                    try? writeRecordUnlocked(record)
                }
                return (.healthy(pid: livePid), targetBundle, 0, 0, record.epoch)
            }

            if let nextAllowed = record.nextAllowedRestartAt, now < nextAllowed {
                return (.throttled(until: nextAllowed, attempt: record.restartAttempts), targetBundle, record.restartAttempts, 0, record.epoch)
            }

            let nextAttempt = record.restartAttempts + 1
            let delay = Self.backoffDelay(forAttempt: nextAttempt, jitterFactor: jitterFactor)
            return (nil, targetBundle, nextAttempt, delay, record.epoch)
        }

        if let early = initialSnapshot.evaluation {
            return early
        }

        // Launch outside stateLockFileURL while holding singleFlightLockFileURL so UI startup
        // can immediately acquire stateLockFileURL during beginActiveSession (SE-R2).
        let targetBundle = initialSnapshot.bundlePath
        let attempt = initialSnapshot.attempt
        let delay = initialSnapshot.delay
        let initialEpoch = initialSnapshot.initialEpoch
        let launchedPid = launcher(targetBundle)

        // SM-R3: Advance recovery watermark ONLY after live PID readback confirmation and epoch CAS.
        return try withFileLock(at: stateLockFileURL, blocking: true) {
            guard var current = readRecordUnlocked() else {
                return .uninitialized
            }
            guard current.epoch == initialEpoch else {
                if current.phase == .stoppedByUser {
                    return .stoppedByUser
                }
                if current.phase == .updating {
                    return .deferredUpdating(expiresAt: current.updatingExpiresAt ?? now)
                }
                if let livePid = current.ownerPid, livePid > 0 {
                    return .healthy(pid: livePid)
                }
                return .singleFlightLocked
            }
            guard current.phase != .stoppedByUser else {
                return .stoppedByUser
            }
            if current.phase == .updating, let expiresAt = current.updatingExpiresAt, now < expiresAt {
                return .deferredUpdating(expiresAt: expiresAt)
            }
            if let pid = launchedPid, pid > 0 {
                if current.ownerPid != pid {
                    current.ownerPid = pid
                    current.activeSince = now
                }
                current.phase = .active
                current.updatingExpiresAt = nil
                current.restartAttempts = attempt
                current.nextAllowedRestartAt = now.addingTimeInterval(delay)
                current.lastRecoveryAt = now
                current.updatedAt = now
                try writeRecordUnlocked(current)
                appendLog("recovered OPL Fleet Bridge (pid=\(pid), attempt=\(attempt), nextBackoff=\(String(format: "%.1fs", delay)))")
                return .recovered(pid: pid, attempt: attempt)
            } else {
                current.restartAttempts = attempt
                current.nextAllowedRestartAt = now.addingTimeInterval(delay)
                current.updatedAt = now
                try writeRecordUnlocked(current)
                appendLog("recovery launch readback failed (attempt=\(attempt), retryIn=\(String(format: "%.1fs", delay)))")
                return .launchFailed(attempt: attempt)
            }
        }
    }

    private func resolveLiveBridgePid(
        recordedPid: Int32?,
        bundlePath: String,
        finder: (String) -> Int32?
    ) -> Int32? {
        if let pid = recordedPid, pid > 0, pid != getpid(),
           Self.isMatchingMainBridgePid(pid, bundlePath: bundlePath) {
            return pid
        }
        return finder(bundlePath)
    }

    public static func isMatchingMainBridgePid(_ pid: Int32, bundlePath: String) -> Bool {
        guard pid > 0, pid != getpid(), FleetBridgeBus.isProcessAlive(pid),
              let execPath = FleetBridgeRuntime.executablePath(pid: pid)
        else {
            return false
        }
        let expectedSuffix = bundlePath + "/Contents/MacOS/OPLFleetBridge"
        guard execPath == expectedSuffix else { return false }
        let args = FleetBridgeRuntime.arguments(pid: pid)
        if args.contains(guardianCheckFlag) || args.contains(markUpdatingFlag) {
            return false
        }
        return true
    }

    /// Scans live PIDs in-process via `proc_listallpids` without spawning `/bin/ps` (SE-R2).
    public static func findLiveMainBridgeProcess(bundlePath: String) -> Int32? {
        let estimated = proc_listallpids(nil, 0)
        guard estimated > 0 else { return nil }
        let capacity = Int(estimated) + 64
        var pids = [pid_t](repeating: 0, count: capacity)
        let bytes = pids.withUnsafeMutableBufferPointer { buf -> Int32 in
            guard let base = buf.baseAddress else { return 0 }
            return proc_listallpids(base, Int32(capacity * MemoryLayout<pid_t>.stride))
        }
        guard bytes > 0 else { return nil }
        let count = min(capacity, Int(bytes) / MemoryLayout<pid_t>.stride)
        let selfPid = getpid()
        for i in 0..<count {
            let pid = pids[i]
            if pid > 1, pid != selfPid, isMatchingMainBridgePid(pid, bundlePath: bundlePath) {
                return pid
            }
        }
        return nil
    }

    public static func launchBridgeAndConfirmPid(bundlePath: String) -> Int32? {
        guard FileManager.default.fileExists(atPath: bundlePath) else { return nil }
        let openURL = URL(fileURLWithPath: "/usr/bin/open")
        _ = EmbeddedLifecycle.captureProcessOutput(
            openURL,
            arguments: ["-g", bundlePath],
            timeoutSeconds: 8.0
        )
        for _ in 0..<20 {
            if let pid = findLiveMainBridgeProcess(bundlePath: bundlePath) {
                return pid
            }
            usleep(100_000)
        }
        _ = EmbeddedLifecycle.captureProcessOutput(
            openURL,
            arguments: ["-n", "-g", bundlePath],
            timeoutSeconds: 8.0
        )
        for _ in 0..<20 {
            if let pid = findLiveMainBridgeProcess(bundlePath: bundlePath) {
                return pid
            }
            usleep(100_000)
        }
        return nil
    }

    public func runCLICheck() -> Int32 {
        switch evaluateAndHeal() {
        case .launchFailed:
            return 1
        default:
            return 0
        }
    }

    // MARK: - LaunchAgent Plist Management (macOS KeepAlive Guardian)

    public static func guardianLaunchAgentPlistDictionary(
        bundlePath: String = FleetBridgeRuntime.installedBundlePath
    ) -> [String: Any] {
        let executable = bundlePath + "/Contents/MacOS/OPLFleetBridge"
        return [
            "Label": guardianLabel,
            "ProgramArguments": [executable, guardianCheckFlag],
            "RunAtLoad": true,
            "StartInterval": guardianIntervalSeconds,
            "ProcessType": "Background",
            "StandardOutPath": "/dev/null",
            "StandardErrorPath": "/dev/null",
        ]
    }

    public static func guardianLaunchAgentPlistData(
        bundlePath: String = FleetBridgeRuntime.installedBundlePath
    ) throws -> Data {
        let dict = guardianLaunchAgentPlistDictionary(bundlePath: bundlePath)
        return try PropertyListSerialization.data(fromPropertyList: dict, format: .xml, options: 0)
    }

    public static func guardianPlistMatchesExpected(
        existingData: Data?,
        bundlePath: String = FleetBridgeRuntime.installedBundlePath
    ) -> Bool {
        guard let existingData,
              let plist = try? PropertyListSerialization.propertyList(from: existingData, options: [], format: nil) as? [String: Any],
              (plist["Label"] as? String) == guardianLabel,
              let args = plist["ProgramArguments"] as? [String],
              args == [bundlePath + "/Contents/MacOS/OPLFleetBridge", guardianCheckFlag],
              (plist["RunAtLoad"] as? Bool) == true,
              (plist["StartInterval"] as? Int) == guardianIntervalSeconds
        else {
            return false
        }
        return true
    }

    /// Ensures the user LaunchAgent guardian is installed and loaded into `gui/<uid>`. Must run off `@MainActor`.
    public func ensureGuardianLaunchAgentInstalled(
        bundlePath: String = FleetBridgeRuntime.installedBundlePath,
        homeDirectory: String = NSHomeDirectory()
    ) {
        guard bundlePath == FleetBridgeRuntime.installedBundlePath,
              FileManager.default.isExecutableFile(atPath: bundlePath + "/Contents/MacOS/OPLFleetBridge")
        else {
            return
        }
        let plistURL = Self.guardianLaunchAgentPlistURL(homeDirectory: homeDirectory)
        let launchAgentsDir = plistURL.deletingLastPathComponent()
        let fm = FileManager.default
        if !fm.fileExists(atPath: launchAgentsDir.path) {
            try? fm.createDirectory(at: launchAgentsDir, withIntermediateDirectories: true, attributes: [.posixPermissions: 0o755])
        }

        let uid = getuid()
        let domain = "gui/\(uid)"
        let serviceTarget = "\(domain)/\(Self.guardianLabel)"
        let launchctl = URL(fileURLWithPath: "/bin/launchctl")

        let existingData = try? Data(contentsOf: plistURL)
        let plistMatches = Self.guardianPlistMatchesExpected(existingData: existingData, bundlePath: bundlePath)
        let isLoaded = (EmbeddedLifecycle.captureProcessOutput(
            launchctl,
            arguments: ["print", serviceTarget],
            timeoutSeconds: 5.0
        )?.terminationStatus == 0)

        if plistMatches && isLoaded {
            return
        }

        guard let expectedData = try? Self.guardianLaunchAgentPlistData(bundlePath: bundlePath) else {
            return
        }
        if isLoaded {
            _ = EmbeddedLifecycle.captureProcessOutput(
                launchctl,
                arguments: ["bootout", domain, plistURL.path],
                timeoutSeconds: 6.0
            )
        }
        do {
            try Self.atomicWriteBytes(expectedData, to: plistURL, permissions: 0o644)
        } catch {
            appendLog("failed to write guardian LaunchAgent plist: \(error)")
            return
        }
        _ = EmbeddedLifecycle.captureProcessOutput(
            launchctl,
            arguments: ["enable", serviceTarget],
            timeoutSeconds: 5.0
        )
        let bootstrap = EmbeddedLifecycle.captureProcessOutput(
            launchctl,
            arguments: ["bootstrap", domain, plistURL.path],
            timeoutSeconds: 8.0
        )
        if let bootstrap, bootstrap.terminationStatus != 0 {
            let errText = bootstrap.stderr.trimmingCharacters(in: .whitespacesAndNewlines)
            appendLog("guardian launchctl bootstrap status=\(bootstrap.terminationStatus): \(errText)")
        }
    }

    // MARK: - Low-Level Lock, Atomic Persistence & Size-Rotated Log (SM-R2, SE-R5)

    private func ensurePrivateBaseDirectory() throws {
        let fm = FileManager.default
        if !fm.fileExists(atPath: baseDirectoryURL.path) {
            try fm.createDirectory(at: baseDirectoryURL, withIntermediateDirectories: true, attributes: [.posixPermissions: 0o700])
        }
        try? fm.setAttributes([.posixPermissions: 0o700], ofItemAtPath: baseDirectoryURL.path)
    }

    private func withFileLock<T>(at lockURL: URL, blocking: Bool, body: () throws -> T) throws -> T {
        try ensurePrivateBaseDirectory()
        let fd = Darwin.open(lockURL.path, O_CREAT | O_RDWR, S_IRUSR | S_IWUSR)
        guard fd >= 0 else {
            throw FleetBridgeLifecycleMutationError.lockOpenFailed(errno)
        }
        defer { Darwin.close(fd) }
        let operation: Int32 = blocking ? LOCK_EX : (LOCK_EX | LOCK_NB)
        if flock(fd, operation) != 0 {
            let err = errno
            if !blocking && (err == EWOULDBLOCK || err == EAGAIN) {
                throw FleetBridgeLifecycleMutationError.lockBusy
            }
            throw FleetBridgeLifecycleMutationError.lockOpenFailed(err)
        }
        defer { _ = flock(fd, LOCK_UN) }
        return try body()
    }

    private func readRecordUnlocked() -> FleetBridgeLifecycleRecord? {
        guard let data = try? Data(contentsOf: lifecycleFileURL) else { return nil }
        let decoder = JSONDecoder()
        decoder.dateDecodingStrategy = .iso8601
        return try? decoder.decode(FleetBridgeLifecycleRecord.self, from: data)
    }

    private func writeRecordUnlocked(_ record: FleetBridgeLifecycleRecord) throws {
        try ensurePrivateBaseDirectory()
        let encoder = JSONEncoder()
        encoder.outputFormatting = [.sortedKeys, .prettyPrinted]
        encoder.dateEncodingStrategy = .iso8601
        let data = try encoder.encode(record)
        try Self.atomicWriteBytes(data, to: lifecycleFileURL, permissions: 0o600)
    }

    private static func atomicWriteBytes(_ data: Data, to targetURL: URL, permissions: mode_t) throws {
        let dirURL = targetURL.deletingLastPathComponent()
        let tempURL = dirURL.appendingPathComponent(".\(targetURL.lastPathComponent).tmp.\(UUID().uuidString)")
        let fd = Darwin.open(tempURL.path, O_CREAT | O_WRONLY | O_TRUNC | O_EXCL, permissions)
        guard fd >= 0 else {
            throw FleetBridgeLifecycleMutationError.atomicWriteFailed(errno)
        }
        var writeSucceeded = false
        defer {
            if fd >= 0 { _ = Darwin.close(fd) }
            if !writeSucceeded { _ = Darwin.unlink(tempURL.path) }
        }
        try data.withUnsafeBytes { rawBuf in
            guard let base = rawBuf.baseAddress else { return }
            var offset = 0
            while offset < rawBuf.count {
                let written = Darwin.write(fd, base.advanced(by: offset), rawBuf.count - offset)
                if written < 0 {
                    if errno == EINTR { continue }
                    throw FleetBridgeLifecycleMutationError.atomicWriteFailed(errno)
                }
                offset += written
            }
        }
        if Darwin.fsync(fd) != 0 {
            throw FleetBridgeLifecycleMutationError.atomicWriteFailed(errno)
        }
        if Darwin.rename(tempURL.path, targetURL.path) != 0 {
            throw FleetBridgeLifecycleMutationError.atomicWriteFailed(errno)
        }
        writeSucceeded = true
        let dirFd = Darwin.open(dirURL.path, O_RDONLY)
        if dirFd >= 0 {
            _ = Darwin.fsync(dirFd)
            _ = Darwin.close(dirFd)
        }
    }

    private func appendLog(_ message: String) {
        try? ensurePrivateBaseDirectory()
        EmbeddedLifecycle.rotateLogFileIfNeeded(
            at: guardianLogFileURL.path,
            maxBytes: Self.maxGuardianLogBytes,
            permissions: 0o600
        )
        let ts = ISO8601DateFormatter().string(from: Date())
        let line = "[\(ts)] \(message)\n"
        guard let data = line.data(using: .utf8),
              let handle = FileHandle(forWritingAtPath: guardianLogFileURL.path)
        else {
            return
        }
        defer { try? handle.close() }
        _ = try? handle.seekToEnd()
        try? handle.write(contentsOf: data)
    }
}
#endif
