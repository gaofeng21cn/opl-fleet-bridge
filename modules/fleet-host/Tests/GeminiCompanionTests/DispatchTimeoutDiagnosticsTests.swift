import BridgePanels
import Foundation
import XCTest

@testable import GeminiCompanion

final class DispatchTimeoutDiagnosticsTests: XCTestCase {
    func testTimeoutBadgesAndLegacyChannelTimeoutInference() {
        let execTimed = FleetBridgeDispatchItem(
            runId: "rc-exec-1",
            executedOn: "gaofeng-mini-m5pro",
            routeChannel: "local",
            commandSummary: "python3 verify.py",
            status: .timedOut,
            startedAt: "2026-12-06T09:34:00Z",
            durationMs: 30_126,
            exitCode: 124,
            timeoutReason: .execTimeout,
            failureExcerpt: "AssertionError: slow fixture"
        )
        XCTAssertEqual(execTimed.inferredTimeoutReason, .execTimeout)
        XCTAssertEqual(execTimed.compactTimeoutBadgeText, "超时 · 30.1s")
        XCTAssertTrue(execTimed.hasDiagnosticDetails)
        XCTAssertEqual(execTimed.cleanedFailureExcerpt, "AssertionError: slow fixture")

        let idleTimed = FleetBridgeDispatchItem(
            runId: "rc-exec-2",
            executedOn: "workstation",
            routeChannel: "lan",
            commandSummary: "pytest -q",
            status: .timedOut,
            startedAt: "2026-12-06T09:40:00Z",
            durationMs: 45_000,
            exitCode: 124,
            timeoutReason: .idleTimeout
        )
        XCTAssertEqual(idleTimed.inferredTimeoutReason, .idleTimeout)
        XCTAssertEqual(idleTimed.compactTimeoutBadgeText, "静默超时 · 45.0s")

        // Legacy remote timeout record without explicit timeoutReason and with nil exitCode infers .channelTimeout
        let legacyChannelTimed = FleetBridgeDispatchItem(
            runId: "rc-exec-bdc2e166ae8c",
            executedOn: "gaofeng-mbp-i9",
            routeChannel: "lan",
            commandSummary: "zsh -lc check.sh",
            status: .timedOut,
            startedAt: "2026-12-06T08:19:00Z",
            durationMs: 30_528,
            exitCode: nil
        )
        XCTAssertEqual(legacyChannelTimed.inferredTimeoutReason, .channelTimeout)
        XCTAssertEqual(legacyChannelTimed.compactTimeoutBadgeText, "通道超时 · 30.5s")
    }

    func testFallbackHostPayloadDecodesTimeoutReasonFailureExcerptAndPromotedJobId() throws {
        let tempDir = FileManager.default.temporaryDirectory
            .appendingPathComponent("opl-dispatch-diag-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: tempDir, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: tempDir) }

        let daemonMeta = #"{"pid": 4242, "version": "0.3.7"}"#
        try daemonMeta.write(
            to: tempDir.appendingPathComponent("daemon.json"),
            atomically: true,
            encoding: .utf8
        )

        let bridgeHostJSON = #"""
        {
          "schema": "opl_fleet_host_bridge_snapshot.v1",
          "remote_running_jobs": 1,
          "nodes": [],
          "recent_dispatches": [
            {
              "run_id": "rc-job-1700000000000-0123456789abcdef",
              "executed_on": "workstation",
              "route_channel": "lan",
              "command_summary": "npm test",
              "status": "started",
              "started_at": "2026-12-06T10:00:00Z",
              "promoted_job_id": "1700000000000-0123456789abcdef"
            },
            {
              "run_id": "rc-exec-idle",
              "executed_on": "workstation",
              "route_channel": "lan",
              "command_summary": "python3 hang.py",
              "status": "timed_out",
              "started_at": "2026-12-06T09:58:00Z",
              "duration_ms": 15200,
              "exit_code": 124,
              "timeout_reason": "idle_timeout",
              "failure_excerpt": "waiting on socket..."
            }
          ]
        }
        """#
        try bridgeHostJSON.write(
            to: tempDir.appendingPathComponent("fleet-bridge-host.json"),
            atomically: true,
            encoding: .utf8
        )

        let payload = try XCTUnwrap(
            FleetBridgeBus.readFallbackHostPayload(stateDir: tempDir.path) { pid in
                pid == 4242
            }
        )
        XCTAssertEqual(payload.recentDispatches.count, 2)
        let promoted = try XCTUnwrap(payload.recentDispatches.first { $0.runId.hasPrefix("rc-job-") })
        XCTAssertEqual(promoted.promotedJobId, "1700000000000-0123456789abcdef")

        let idle = try XCTUnwrap(payload.recentDispatches.first { $0.runId == "rc-exec-idle" })
        XCTAssertEqual(idle.timeoutReason, .idleTimeout)
        XCTAssertEqual(idle.compactTimeoutBadgeText, "静默超时 · 15.2s")
        XCTAssertEqual(idle.cleanedFailureExcerpt, "waiting on socket...")
    }
}
