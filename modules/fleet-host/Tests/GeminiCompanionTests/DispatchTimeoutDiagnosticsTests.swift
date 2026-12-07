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

    func testRepoStewardRoutineProbeFilteringAndIntentTitles() {
        let mergeSuccessTruncated = FleetBridgeDispatchItem(
            runId: "job_mxdtgr5e_333375",
            originCarrier: "repo-steward",
            originContext: "repo-steward",
            executedOn: "gaofeng-mini-m5pro",
            routeChannel: "agent_runner",
            commandSummary: #"{"op":"merge_pr","repo":"gaofeng21cn/one-person-lab-cloud","pr_number":1455,"reviewed_head_sha":"40ca0eca588420c9da560d96b03d9d3d9d4890f1","merge_method":"squas"#,
            status: .completed,
            startedAt: "2026-12-07T22:02:58.034Z",
            durationMs: 8625,
            exitCode: 0
        )
        XCTAssertFalse(mergeSuccessTruncated.isRoutineConnectivityProbe)
        XCTAssertEqual(mergeSuccessTruncated.humanIntentTitle, "合并 PR #1455 · one-person-lab-cloud")

        let worktreeCreate = FleetBridgeDispatchItem(
            runId: "job_mxdtg34k_66fdbb",
            originCarrier: "repo-steward",
            originContext: "repo-steward",
            executedOn: "gaofeng-mini-m5pro",
            routeChannel: "agent_runner",
            commandSummary: #"{"op":"worktree_create","repo":"gaofeng21cn/u60-pro-companion","topic":"align-semver-tags-and-channel-release"}"#,
            status: .completed,
            startedAt: "2026-12-07T22:02:26.900Z",
            durationMs: 2924,
            exitCode: 0
        )
        XCTAssertFalse(worktreeCreate.isRoutineConnectivityProbe)
        XCTAssertEqual(worktreeCreate.humanIntentTitle, "创建修复工作树 · u60-pro-companion")

        for (op, cmd) in [
            ("gh_read", #"{"op":"gh_read","args":["pr","diff","1455","--repo","gaofeng21cn/one-person-lab-cloud"]}"#),
            ("local_read", #"{"op":"local_read","repo":"gaofeng21cn/one-person-lab-cloud","git_args":["status"]}"#),
            ("doctor", #"{"op":"doctor"}"#),
            ("snapshot", #"{"op":"snapshot","repos":["gaofeng21cn/opl-flow"]}"#),
        ] {
            let probe = FleetBridgeDispatchItem(
                runId: "job_probe_\(op)",
                originCarrier: "repo-steward",
                originContext: "repo-steward",
                executedOn: "gaofeng-mini-m5pro",
                routeChannel: "agent_runner",
                commandSummary: cmd,
                status: .completed,
                startedAt: "2026-12-07T22:01:14.168Z",
                durationMs: 1285,
                exitCode: 0
            )
            XCTAssertTrue(probe.isRoutineConnectivityProbe, "Expected \(op) to fold as routine probe")
            XCTAssertEqual(probe.humanIntentTitle, "GitHub 仓库自动巡检")
        }

        let failedRead = FleetBridgeDispatchItem(
            runId: "job_probe_fail",
            originCarrier: "repo-steward",
            originContext: "repo-steward",
            executedOn: "gaofeng-mini-m5pro",
            routeChannel: "agent_runner",
            commandSummary: #"{"op":"gh_read","args":["pr","view","1"]}"#,
            status: .failed,
            startedAt: "2026-12-07T22:01:14.168Z",
            durationMs: 900,
            exitCode: 1
        )
        XCTAssertFalse(failedRead.isRoutineConnectivityProbe)

        let slowRead = FleetBridgeDispatchItem(
            runId: "job_probe_slow",
            originCarrier: "repo-steward",
            originContext: "repo-steward",
            executedOn: "gaofeng-mini-m5pro",
            routeChannel: "agent_runner",
            commandSummary: #"{"op":"gh_read","args":["pr","view","1"]}"#,
            status: .completed,
            startedAt: "2026-12-07T22:01:14.168Z",
            durationMs: 10_000,
            exitCode: 0
        )
        XCTAssertFalse(slowRead.isRoutineConnectivityProbe)
    }
}
