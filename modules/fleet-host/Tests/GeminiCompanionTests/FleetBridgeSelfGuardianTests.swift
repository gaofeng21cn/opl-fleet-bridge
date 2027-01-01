#if os(macOS)
import Darwin
import Foundation
import XCTest
@testable import BridgePanels

final class FleetBridgeSelfGuardianTests: XCTestCase {
    private var tempDirectoryURL: URL!

    override func setUpWithError() throws {
        try super.setUpWithError()
        tempDirectoryURL = FileManager.default.temporaryDirectory
            .appendingPathComponent("opl-bridge-guardian-tests-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(
            at: tempDirectoryURL,
            withIntermediateDirectories: true,
            attributes: [.posixPermissions: 0o700]
        )
    }

    override func tearDownWithError() throws {
        if let tempDirectoryURL {
            try? FileManager.default.removeItem(at: tempDirectoryURL)
        }
        try super.tearDownWithError()
    }

    // MARK: - SM-R4(a): Concurrent Single-Flight Contention & Stale Epoch CAS Rejection

    func testSingleFlightLockPreventsConcurrentDuplicateRecoveryLaunch() throws {
        let guardian = FleetBridgeSelfGuardian(baseDirectoryURL: tempDirectoryURL)
        let t0 = Date(timeIntervalSince1970: 1_700_000_000)
        _ = try guardian.beginActiveSession(
            pid: 42_001,
            bundlePath: "/Applications/OPL Fleet Bridge.app",
            appVersion: "1.2.8",
            appBuild: "1020800",
            now: t0
        )

        let lockFd = Darwin.open(guardian.singleFlightLockFileURL.path, O_CREAT | O_RDWR, S_IRUSR | S_IWUSR)
        XCTAssertGreaterThanOrEqual(lockFd, 0)
        defer {
            _ = flock(lockFd, LOCK_UN)
            _ = Darwin.close(lockFd)
        }
        XCTAssertEqual(flock(lockFd, LOCK_EX | LOCK_NB), 0)

        var launchCount = 0
        let outcome = guardian.evaluateAndHeal(
            now: t0.addingTimeInterval(5),
            jitterFactor: 1.0,
            findRunningBridgePid: { _ in nil },
            launcher: { _ in
                launchCount += 1
                return 42_002
            }
        )

        XCTAssertEqual(outcome, .singleFlightLocked)
        XCTAssertEqual(launchCount, 0)
    }

    func testStaleEpochHeartbeatAndStaleQuitAreRejectedByCAS() throws {
        let guardian = FleetBridgeSelfGuardian(baseDirectoryURL: tempDirectoryURL)
        let t0 = Date(timeIntervalSince1970: 1_700_000_000)
        let first = try guardian.beginActiveSession(pid: 10_001, now: t0)
        let second = try guardian.beginActiveSession(pid: 10_002, now: t0.addingTimeInterval(1))
        XCTAssertEqual(first.epoch, 1)
        XCTAssertEqual(second.epoch, 2)

        XCTAssertThrowsError(try guardian.heartbeatActive(pid: 10_001, expectedEpoch: first.epoch, now: t0.addingTimeInterval(2))) { err in
            XCTAssertEqual(err as? FleetBridgeLifecycleMutationError, .staleEpoch(expected: 1, actual: 2))
        }
        XCTAssertThrowsError(try guardian.heartbeatActive(pid: 99_999, expectedEpoch: second.epoch, now: t0.addingTimeInterval(2))) { err in
            XCTAssertEqual(err as? FleetBridgeLifecycleMutationError, .ownerMismatch(expected: 99_999, actual: 10_002))
        }
        XCTAssertThrowsError(try guardian.recordStoppedByUser(expectedEpoch: first.epoch, expectedPid: 10_001, now: t0.addingTimeInterval(3))) { err in
            XCTAssertEqual(err as? FleetBridgeLifecycleMutationError, .staleEpoch(expected: 1, actual: 2))
        }
        XCTAssertEqual(guardian.readRecord()?.phase, .active)
        XCTAssertEqual(guardian.readRecord()?.ownerPid, 10_002)
    }

    // MARK: - SM-R4(b): Crash Recovery, SM-R3 Readback Gate, SE-R4 Backoff & Expired Updating Lease

    func testCrashRecoveryEnforcesReadbackBeforeAdvancingWatermarkAndEscalatesBackoff() throws {
        let guardian = FleetBridgeSelfGuardian(baseDirectoryURL: tempDirectoryURL)
        let t0 = Date(timeIntervalSince1970: 1_700_000_000)
        _ = try guardian.beginActiveSession(pid: 20_001, appVersion: "1.2.8", appBuild: "1020800", now: t0)

        // 1. Failed launch readback (SM-R3): must NOT record lastRecoveryAt, must schedule backoff (2s * 1.0 = 2s).
        let failEval = guardian.evaluateAndHeal(
            now: t0.addingTimeInterval(10),
            jitterFactor: 1.0,
            findRunningBridgePid: { _ in nil },
            launcher: { _ in nil }
        )
        XCTAssertEqual(failEval, .launchFailed(attempt: 1))
        let afterFail = try XCTUnwrap(guardian.readRecord())
        XCTAssertNil(afterFail.lastRecoveryAt)
        XCTAssertEqual(afterFail.restartAttempts, 1)
        XCTAssertEqual(afterFail.nextAllowedRestartAt, t0.addingTimeInterval(12))

        // 2. Probe during backoff window is throttled without launching.
        var prematureLaunches = 0
        let throttled = guardian.evaluateAndHeal(
            now: t0.addingTimeInterval(11),
            jitterFactor: 1.0,
            findRunningBridgePid: { _ in nil },
            launcher: { _ in
                prematureLaunches += 1
                return 20_002
            }
        )
        XCTAssertEqual(throttled, .throttled(until: t0.addingTimeInterval(12), attempt: 1))
        XCTAssertEqual(prematureLaunches, 0)

        // 3. Probe after backoff succeeds with verified PID readback (attempt 2 -> 5s * 0.8 = 4.0s backoff).
        let tRecover = t0.addingTimeInterval(13)
        let recovered = guardian.evaluateAndHeal(
            now: tRecover,
            jitterFactor: 0.8,
            findRunningBridgePid: { _ in nil },
            launcher: { _ in 20_002 }
        )
        XCTAssertEqual(recovered, .recovered(pid: 20_002, attempt: 2))
        let afterRecover = try XCTUnwrap(guardian.readRecord())
        XCTAssertEqual(afterRecover.lastRecoveryAt, tRecover)
        XCTAssertEqual(afterRecover.ownerPid, 20_002)
        XCTAssertEqual(afterRecover.restartAttempts, 2)
        let nextAllowed = try XCTUnwrap(afterRecover.nextAllowedRestartAt)
        XCTAssertEqual(nextAllowed.timeIntervalSince(tRecover), 4.0, accuracy: 0.001)

        // 4. Crash-on-launch preservation: new session starting within <60s preserves restartAttempts=2.
        let quickSession = try guardian.beginActiveSession(pid: 20_002, now: tRecover.addingTimeInterval(0.5))
        XCTAssertEqual(quickSession.restartAttempts, 2)

        // 5. Once healthy for >= 60s, heartbeat resets restartAttempts and nextAllowedRestartAt.
        let healthy = try guardian.heartbeatActive(
            pid: 20_002,
            expectedEpoch: quickSession.epoch,
            now: tRecover.addingTimeInterval(65)
        )
        XCTAssertEqual(healthy.restartAttempts, 0)
        XCTAssertNil(healthy.nextAllowedRestartAt)
    }

    func testUpdatingLeaseDefersWhileValidAndRecoversIdempotentlyAfterExpiry() throws {
        let guardian = FleetBridgeSelfGuardian(baseDirectoryURL: tempDirectoryURL)
        let t0 = Date(timeIntervalSince1970: 1_700_000_000)
        _ = try guardian.beginActiveSession(pid: 30_001, now: t0)
        let updating = try guardian.markUpdating(leaseDuration: 30, now: t0.addingTimeInterval(5))
        XCTAssertEqual(updating.phase, .updating)

        // During valid lease window, guardian holds off.
        let deferred = guardian.evaluateAndHeal(
            now: t0.addingTimeInterval(20),
            jitterFactor: 1.0,
            findRunningBridgePid: { _ in nil },
            launcher: { _ in
                XCTFail("Should not launch while updating lease is unexpired")
                return nil
            }
        )
        XCTAssertEqual(deferred, .deferredUpdating(expiresAt: t0.addingTimeInterval(35)))

        // After lease expiry (simulating mid-upgrade interruption), guardian recovers the app.
        let expiredEval = guardian.evaluateAndHeal(
            now: t0.addingTimeInterval(36),
            jitterFactor: 1.0,
            findRunningBridgePid: { _ in nil },
            launcher: { _ in 30_002 }
        )
        XCTAssertEqual(expiredEval, .recovered(pid: 30_002, attempt: 1))
        XCTAssertEqual(guardian.readRecord()?.phase, .active)
        XCTAssertNil(guardian.readRecord()?.updatingExpiresAt)
    }

    // MARK: - SM-R4(c): Terminal Monotonicity After Intentional User Quit

    func testStoppedByUserPreventsAutoRestartAndRejectsLateHeartbeatsUntilNextSession() throws {
        let guardian = FleetBridgeSelfGuardian(baseDirectoryURL: tempDirectoryURL)
        let t0 = Date(timeIntervalSince1970: 1_700_000_000)
        let active = try guardian.beginActiveSession(pid: 50_001, now: t0)
        let stopped = try guardian.recordStoppedByUser(expectedEpoch: active.epoch, expectedPid: 50_001, now: t0.addingTimeInterval(10))
        XCTAssertEqual(stopped.phase, .stoppedByUser)
        XCTAssertGreaterThan(stopped.epoch, active.epoch)

        // Late heartbeat from old session is rejected monotonically.
        XCTAssertThrowsError(try guardian.heartbeatActive(pid: 50_001, expectedEpoch: active.epoch, now: t0.addingTimeInterval(11)))

        // Guardian check must never restart an intentionally user-stopped Bridge.
        let eval = guardian.evaluateAndHeal(
            now: t0.addingTimeInterval(20),
            jitterFactor: 1.0,
            findRunningBridgePid: { _ in nil },
            launcher: { _ in
                XCTFail("Must never auto-launch when phase == stopped_by_user")
                return nil
            }
        )
        XCTAssertEqual(eval, .stoppedByUser)

        // User explicitly opens the app again -> clean new epoch with zeroed backoff.
        let reopened = try guardian.beginActiveSession(pid: 50_009, now: t0.addingTimeInterval(30))
        XCTAssertEqual(reopened.phase, .active)
        XCTAssertEqual(reopened.epoch, stopped.epoch + 1)
        XCTAssertEqual(reopened.restartAttempts, 0)
    }

    // MARK: - Disk-Bundle Hot-Upgrade Convergence & LaunchAgent Plist Contract

    func testHotUpgradeSelfRelaunchPolicyGatesOnIdlePopoverMatrixAndJobs() {
        let canonical = FleetBridgeRuntime.installedBundlePath
        XCTAssertTrue(FleetBridgeSelfGuardian.shouldSelfRelaunchForUpdatedDiskBundle(
            bundlePath: canonical,
            runningBuild: "1020600",
            onDiskBuild: "1020800",
            onDiskExecutableExists: true,
            isQuitting: false,
            isPopoverShown: false,
            isMatrixWindowOpen: false,
            activeJobCount: 0
        ))
        XCTAssertFalse(FleetBridgeSelfGuardian.shouldSelfRelaunchForUpdatedDiskBundle(
            bundlePath: canonical,
            runningBuild: "1020800",
            onDiskBuild: "1020800",
            onDiskExecutableExists: true,
            isQuitting: false,
            isPopoverShown: false,
            isMatrixWindowOpen: false,
            activeJobCount: 0
        ))
        XCTAssertFalse(FleetBridgeSelfGuardian.shouldSelfRelaunchForUpdatedDiskBundle(
            bundlePath: canonical,
            runningBuild: "1020600",
            onDiskBuild: "1020800",
            onDiskExecutableExists: true,
            isQuitting: false,
            isPopoverShown: true,
            isMatrixWindowOpen: false,
            activeJobCount: 0
        ))
        XCTAssertFalse(FleetBridgeSelfGuardian.shouldSelfRelaunchForUpdatedDiskBundle(
            bundlePath: canonical,
            runningBuild: "1020600",
            onDiskBuild: "1020800",
            onDiskExecutableExists: true,
            isQuitting: false,
            isPopoverShown: false,
            isMatrixWindowOpen: false,
            activeJobCount: 2
        ))
    }

    func testGuardianLaunchAgentPlistMatchesContract() throws {
        let data = try FleetBridgeSelfGuardian.guardianLaunchAgentPlistData(
            bundlePath: "/Applications/OPL Fleet Bridge.app"
        )
        XCTAssertTrue(FleetBridgeSelfGuardian.guardianPlistMatchesExpected(
            existingData: data,
            bundlePath: "/Applications/OPL Fleet Bridge.app"
        ))
        XCTAssertFalse(FleetBridgeSelfGuardian.guardianPlistMatchesExpected(
            existingData: data,
            bundlePath: "/tmp/Other.app"
        ))
    }

    func testEpochCasPreventsOverwritingConcurrentUpdatingLeaseOrNewSession() throws {
        let guardian = FleetBridgeSelfGuardian(baseDirectoryURL: tempDirectoryURL)
        let t0 = Date(timeIntervalSince1970: 1_700_000_000)
        let initial = try guardian.beginActiveSession(pid: 60_001, now: t0)
        let updateExpires = t0.addingTimeInterval(90)

        var concurrentUpdatingRecord: FleetBridgeLifecycleRecord?
        let outcomeAfterUpdating = guardian.evaluateAndHeal(
            now: t0.addingTimeInterval(5),
            jitterFactor: 1.0,
            findRunningBridgePid: { _ in nil },
            launcher: { _ in
                concurrentUpdatingRecord = try? guardian.markUpdating(leaseDuration: 85, now: t0.addingTimeInterval(5))
                return 60_002
            }
        )
        XCTAssertNotNil(concurrentUpdatingRecord)
        XCTAssertEqual(outcomeAfterUpdating, .deferredUpdating(expiresAt: updateExpires))
        let persistedAfterUpdating = try XCTUnwrap(guardian.readRecord())
        XCTAssertEqual(persistedAfterUpdating.phase, .updating)
        XCTAssertEqual(persistedAfterUpdating.epoch, initial.epoch + 1)
        XCTAssertEqual(persistedAfterUpdating.updatingExpiresAt, updateExpires)

        // Reset to active, then simulate concurrent beginActiveSession during launcher()
        let reset = try guardian.beginActiveSession(pid: 60_010, now: t0.addingTimeInterval(100))
        let outcomeAfterNewSession = guardian.evaluateAndHeal(
            now: t0.addingTimeInterval(105),
            jitterFactor: 1.0,
            findRunningBridgePid: { _ in nil },
            launcher: { _ in
                _ = try? guardian.beginActiveSession(pid: 60_099, now: t0.addingTimeInterval(106))
                return 60_011
            }
        )
        XCTAssertEqual(outcomeAfterNewSession, .healthy(pid: 60_099))
        let persistedAfterNewSession = try XCTUnwrap(guardian.readRecord())
        XCTAssertEqual(persistedAfterNewSession.epoch, reset.epoch + 1)
        XCTAssertEqual(persistedAfterNewSession.ownerPid, 60_099)
    }

    func testHotUpgradeRelaunchLockIsSingleInstanceAndMarksUpdating() throws {
        let guardian = FleetBridgeSelfGuardian(baseDirectoryURL: tempDirectoryURL)
        let t0 = Date(timeIntervalSince1970: 1_700_000_000)
        _ = try guardian.beginActiveSession(pid: 70_001, now: t0)

        let fd1 = guardian.tryAcquireHotUpgradeRelaunchLock(leaseDuration: 30, now: t0.addingTimeInterval(2))
        XCTAssertNotNil(fd1)
        XCTAssertEqual(guardian.readRecord()?.phase, .updating)

        // Concurrent second acquisition must be rejected while first lock fd is held
        let fd2 = guardian.tryAcquireHotUpgradeRelaunchLock(leaseDuration: 30, now: t0.addingTimeInterval(3))
        XCTAssertNil(fd2)

        if let fd1 {
            _ = flock(fd1, LOCK_UN)
            _ = Darwin.close(fd1)
        }
        let fd3 = guardian.tryAcquireHotUpgradeRelaunchLock(leaseDuration: 30, now: t0.addingTimeInterval(4))
        XCTAssertNotNil(fd3)
        if let fd3 {
            _ = flock(fd3, LOCK_UN)
            _ = Darwin.close(fd3)
        }
    }
}
#endif
