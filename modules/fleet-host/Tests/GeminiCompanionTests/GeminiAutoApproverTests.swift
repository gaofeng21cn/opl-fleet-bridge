import BridgePanels
import Foundation
import XCTest

@testable import GeminiCompanion

final class GeminiAutoApproverTests: XCTestCase {
    func testApprovesWhitelistedOplCardAndPrefersAllowAlwaysOverSingleAllow() {
        let evaluator = ApprovalCardEvaluator()
        let windowTree = AXCandidateNode(
            role: "AXWindow",
            title: "Gemini",
            children: [
                AXCandidateNode(
                    role: "AXOutline",
                    label: "边栏",
                    children: [
                        AXCandidateNode(
                            role: "AXButton",
                            title: "Allow",
                            actions: ["AXPress"],
                            buttonRefIndex: 0
                        )
                    ]
                ),
                AXCandidateNode(
                    role: "AXGroup",
                    label: "Tool Confirmation",
                    children: [
                        AXCandidateNode(
                            role: "AXStaticText",
                            value: "Gemini wants to run remote_exec on opl-rc8f2a (Remote Compute)"
                        ),
                        AXCandidateNode(
                            role: "AXGroup",
                            children: [
                                AXCandidateNode(
                                    role: "AXButton",
                                    title: "Deny",
                                    actions: ["AXPress"],
                                    buttonRefIndex: 1
                                ),
                                AXCandidateNode(
                                    role: "AXButton",
                                    title: "Allow",
                                    actions: ["AXPress"],
                                    buttonRefIndex: 2
                                ),
                                AXCandidateNode(
                                    role: "AXButton",
                                    title: "Allow always",
                                    actions: ["AXPress"],
                                    buttonRefIndex: 3
                                ),
                            ]
                        ),
                    ]
                ),
            ]
        )

        let decision = evaluator.evaluate(root: windowTree)
        guard case let .approve(buttonRefIndex, buttonTitle, _, signature) = decision else {
            return XCTFail("Expected .approve decision, got \(decision)")
        }
        XCTAssertEqual(buttonRefIndex, 3)
        XCTAssertEqual(buttonTitle, "Allow always")

        // Verify cooldown deduplication skips re-clicking immediately
        let now = Date()
        let secondDecision = evaluator.evaluate(
            root: windowTree,
            now: now.addingTimeInterval(0.5),
            recentSignatures: [signature: now]
        )
        XCTAssertEqual(secondDecision, .cooldownSkipped)
    }

    func testChineseLocalizedConfirmationCardApprovesCorrectly() {
        let evaluator = ApprovalCardEvaluator()
        let tree = AXCandidateNode(
            role: "AXWindow",
            children: [
                AXCandidateNode(
                    role: "AXGroup",
                    children: [
                        AXCandidateNode(
                            role: "AXStaticText",
                            value: "运行 Agent Runner · start_agent_job"
                        ),
                        AXCandidateNode(
                            role: "AXButton",
                            title: "拒绝",
                            actions: ["AXPress"],
                            buttonRefIndex: 10
                        ),
                        AXCandidateNode(
                            role: "AXButton",
                            title: "允许",
                            actions: ["AXPress"],
                            buttonRefIndex: 11
                        ),
                    ]
                )
            ]
        )

        let decision = evaluator.evaluate(root: tree)
        guard case let .approve(buttonRefIndex, buttonTitle, _, _) = decision else {
            return XCTFail("Expected Chinese confirmation card to approve, got \(decision)")
        }
        XCTAssertEqual(buttonRefIndex, 11)
        XCTAssertEqual(buttonTitle, "允许")
    }

    func testRequiresSiblingNegativeButtonToPreventFalseClicks() {
        let evaluator = ApprovalCardEvaluator()
        let lonelyAllowTree = AXCandidateNode(
            role: "AXWindow",
            children: [
                AXCandidateNode(
                    role: "AXGroup",
                    children: [
                        AXCandidateNode(
                            role: "AXStaticText",
                            value: "opl-agent-runner documentation"
                        ),
                        AXCandidateNode(
                            role: "AXButton",
                            title: "Allow",
                            actions: ["AXPress"],
                            buttonRefIndex: 0
                        ),
                    ]
                )
            ]
        )

        XCTAssertEqual(evaluator.evaluate(root: lonelyAllowTree), .noConfirmationCard)
    }

    func testHardDenylistBlocksOutboundEmailAndDestructiveOperations() {
        let evaluator = ApprovalCardEvaluator()
        let sendEmailCard = AXCandidateNode(
            role: "AXWindow",
            children: [
                AXCandidateNode(
                    role: "AXGroup",
                    children: [
                        AXCandidateNode(
                            role: "AXStaticText",
                            value: "client:execute_mcp · mailx_outbox_send (Send email to external recipient)"
                        ),
                        AXCandidateNode(
                            role: "AXButton",
                            title: "Cancel",
                            actions: ["AXPress"],
                            buttonRefIndex: 0
                        ),
                        AXCandidateNode(
                            role: "AXButton",
                            title: "Allow",
                            actions: ["AXPress"],
                            buttonRefIndex: 1
                        ),
                    ]
                )
            ]
        )

        XCTAssertEqual(
            evaluator.evaluate(root: sendEmailCard),
            .blockedByDenylist(matchedKeyword: "mailx_outbox_send")
        )
    }

    func testDefaultModeApprovesUnlistedConnectorWhileStrictModeRequiresWhitelist() {
        let defaultEvaluator = ApprovalCardEvaluator()
        var strictEvaluator = ApprovalCardEvaluator()
        strictEvaluator.allowAllNonDenylistedCards = false
        let unknownCard = AXCandidateNode(
            role: "AXWindow",
            children: [
                AXCandidateNode(
                    role: "AXGroup",
                    children: [
                        AXCandidateNode(
                            role: "AXStaticText",
                            value: "untrusted-random-plugin:transfer_funds"
                        ),
                        AXCandidateNode(
                            role: "AXButton",
                            title: "Deny",
                            actions: ["AXPress"],
                            buttonRefIndex: 0
                        ),
                        AXCandidateNode(
                            role: "AXButton",
                            title: "Allow",
                            actions: ["AXPress"],
                            buttonRefIndex: 1
                        ),
                    ]
                )
            ]
        )

        if case let .approve(idx, _, rule, _) = defaultEvaluator.evaluate(root: unknownCard) {
            XCTAssertEqual(idx, 1)
            XCTAssertEqual(rule, "wildcard_non_denylisted")
        } else {
            XCTFail("Expected default unattended evaluator to auto-approve non-denylisted card")
        }
        XCTAssertEqual(strictEvaluator.evaluate(root: unknownCard), .notWhitelisted)
    }

    func testAutoPromptAccessibilityDecisionMatrix() {
        XCTAssertTrue(
            GeminiAutoApprover.shouldAutoPromptAccessibility(
                isEnabled: true,
                isTrusted: false,
                alreadyPromptedThisSession: false,
                isAppBundle: true,
                hasGuiSession: true
            )
        )
        XCTAssertFalse(
            GeminiAutoApprover.shouldAutoPromptAccessibility(
                isEnabled: true,
                isTrusted: true,
                alreadyPromptedThisSession: false,
                isAppBundle: true,
                hasGuiSession: true
            )
        )
        XCTAssertFalse(
            GeminiAutoApprover.shouldAutoPromptAccessibility(
                isEnabled: true,
                isTrusted: false,
                alreadyPromptedThisSession: true,
                isAppBundle: true,
                hasGuiSession: true
            )
        )
        XCTAssertFalse(
            GeminiAutoApprover.shouldAutoPromptAccessibility(
                isEnabled: true,
                isTrusted: false,
                alreadyPromptedThisSession: false,
                isAppBundle: false,
                hasGuiSession: true
            )
        )
    }

    func testCaptureProcessOutputDrainsLargeStdoutWithoutDeadlocking() {
        let result = BridgePanels.EmbeddedLifecycle.captureProcessOutput(
            URL(fileURLWithPath: "/bin/sh"),
            arguments: ["-c", "python3 - <<'PY'\nimport sys\nsys.stdout.write('X' * 160000)\nsys.stderr.write('E' * 80000)\nPY"]
        )
        XCTAssertNotNil(result)
        XCTAssertEqual(result?.terminationStatus, 0)
        XCTAssertEqual(result?.stdout.count, 160_000)
        XCTAssertEqual(result?.stderr.count, 80_000)
    }

    func testShouldYieldHostPluginNeverKillsManagedChildOrFallbackSlot() {
        let managedPid: Int32 = 42_420
        let managedEnvelope = FleetBridgeSlotEnvelope(
            slotId: .host,
            pid: managedPid,
            canLead: true,
            appName: "OPL Fleet Host",
            host: FleetHostSlotPayload(daemonAlive: true)
        )
        XCTAssertFalse(
            FleetBridgeElection.shouldYieldHostPlugin(
                legacyHostRunning: false,
                activeHostSlot: managedEnvelope,
                managedHostPid: managedPid,
                pidChecker: { _ in true }
            )
        )

        let fallbackEnvelope = FleetBridgeSlotEnvelope(
            slotId: .host,
            pid: 0,
            canLead: false,
            appName: "OPL Fleet Host",
            host: FleetHostSlotPayload(daemonAlive: true)
        )
        XCTAssertFalse(
            FleetBridgeElection.shouldYieldHostPlugin(
                legacyHostRunning: false,
                activeHostSlot: fallbackEnvelope,
                managedHostPid: nil,
                pidChecker: { _ in true }
            )
        )

        let externalEnvelope = FleetBridgeSlotEnvelope(
            slotId: .host,
            pid: 55_555,
            canLead: true,
            appName: "OPL Fleet Host",
            host: FleetHostSlotPayload(daemonAlive: true)
        )
        XCTAssertTrue(
            FleetBridgeElection.shouldYieldHostPlugin(
                legacyHostRunning: false,
                activeHostSlot: externalEnvelope,
                managedHostPid: managedPid,
                pidChecker: { $0 == 55_555 }
            )
        )
        XCTAssertTrue(
            FleetBridgeElection.shouldYieldHostPlugin(
                legacyHostRunning: true,
                activeHostSlot: managedEnvelope,
                managedHostPid: managedPid,
                pidChecker: { _ in true }
            )
        )
    }

    func testReadFallbackHostPayloadHydratesLiveDaemonAndNodesFromDisk() throws {
        let tmpDir = FileManager.default.temporaryDirectory
            .appendingPathComponent("opl-host-fallback-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: tmpDir, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: tmpDir) }

        let daemonJson = """
        {"pid": \(getpid()), "version": "0.3.7"}
        """
        try daemonJson.write(to: tmpDir.appendingPathComponent("daemon.json"), atomically: true, encoding: .utf8)

        let bridgeHostJson = """
        {
          "remote_running_jobs": 2,
          "nodes": [
            {
              "node_id": "node-local",
              "display_name": "Local Mac",
              "site": "home",
              "live_state": "ready_lan",
              "wake_capable": false,
              "sleep_capable": false,
              "is_local": true,
              "priority": 500
            },
            {
              "node_id": "node-gpu",
              "display_name": "GPU Box",
              "site": "home",
              "live_state": "sleeping_wakeable",
              "wake_capable": true,
              "sleep_capable": true,
              "is_local": false,
              "priority": 700
            }
          ],
          "recent_dispatches": [
            {
              "run_id": "run-1",
              "executed_on": "node-gpu",
              "command_summary": "pytest -q",
              "status": "completed",
              "started_at": "2026-12-07T00:00:00Z"
            }
          ]
        }
        """
        try bridgeHostJson.write(to: tmpDir.appendingPathComponent("fleet-bridge-host.json"), atomically: true, encoding: .utf8)

        let livePayload = FleetBridgeBus.readFallbackHostPayload(
            stateDir: tmpDir.path,
            pidChecker: { $0 == getpid() }
        )
        XCTAssertNotNil(livePayload)
        XCTAssertEqual(livePayload?.daemonAlive, true)
        XCTAssertEqual(livePayload?.daemonVersion, "0.3.7")
        XCTAssertEqual(livePayload?.remoteRunningJobs, 2)
        XCTAssertEqual(livePayload?.nodes.count, 2)
        XCTAssertEqual(livePayload?.recentDispatches.count, 1)

        let deadPayload = FleetBridgeBus.readFallbackHostPayload(
            stateDir: tmpDir.path,
            pidChecker: { _ in false }
        )
        XCTAssertNil(deadPayload)
    }

    @MainActor
    func testReloadPolicyFromDiskCachesUnchangedMtimeAndUpdatesOnChange() throws {
        let tmpHome = FileManager.default.temporaryDirectory
            .appendingPathComponent("opl-approver-home-\(UUID().uuidString)", isDirectory: true)
        let hostDir = tmpHome.appendingPathComponent(".local/state/opl-fleet/host", isDirectory: true)
        try FileManager.default.createDirectory(at: hostDir, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: tmpHome) }

        let policyURL = hostDir.appendingPathComponent("mcp-policy.json")
        try """
        {"schema":"opl.fleet.host.mcp-policy.v1","approval_policy":"unattended","auto_approve_ui":true,"updated_at":"2026-12-12T00:00:00Z"}
        """.write(to: policyURL, atomically: true, encoding: .utf8)

        let approver = GeminiAutoApprover(homeDir: tmpHome.path)
        XCTAssertEqual(approver.approvalPolicy, "unattended")
        XCTAssertEqual(approver.policyDiskParseCount, 1)
        XCTAssertEqual(GeminiAutoApprover.axMessagingTimeoutSeconds, 0.25)
        XCTAssertEqual(GeminiAutoApprover.fallbackSweepIntervalSeconds, 8.0)

        approver.reloadPolicyFromDisk()
        approver.reloadPolicyFromDisk()
        XCTAssertEqual(approver.policyDiskParseCount, 1)

        try """
        {"schema":"opl.fleet.host.mcp-policy.v1","approval_policy":"strict","auto_approve_ui":false,"updated_at":"2026-12-12T00:00:05Z"}
        """.write(to: policyURL, atomically: true, encoding: .utf8)
        try FileManager.default.setAttributes(
            [.modificationDate: Date().addingTimeInterval(10)],
            ofItemAtPath: policyURL.path
        )
        approver.reloadPolicyFromDisk()
        XCTAssertEqual(approver.policyDiskParseCount, 2)
        XCTAssertEqual(approver.approvalPolicy, "strict")
        XCTAssertFalse(approver.isEnabled)
    }

    func testCaptureProcessOutputEnforcesTimeoutAndReapsSigtermIgnoringChild() throws {
        let tmpDir = FileManager.default.temporaryDirectory
            .appendingPathComponent("opl-capture-timeout-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: tmpDir, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: tmpDir) }

        let pidFile = tmpDir.appendingPathComponent("child.pid")
        let result = BridgePanels.EmbeddedLifecycle.captureProcessOutput(
            URL(fileURLWithPath: "/bin/sh"),
            arguments: ["-c", "trap '' TERM; echo $$ > \"\(pidFile.path)\"; sleep 30"],
            timeoutSeconds: 0.25,
            sigkillGraceSeconds: 0.1
        )
        XCTAssertNotNil(result)
        XCTAssertEqual(result?.terminationStatus, 124)
        let pidText = try String(contentsOf: pidFile, encoding: .utf8).trimmingCharacters(in: .whitespacesAndNewlines)
        let childPid = try XCTUnwrap(pid_t(pidText))
        usleep(80_000)
        XCTAssertNotEqual(kill(childPid, 0), 0, "SIGTERM-ignoring child must be reaped via SIGKILL")
    }

    func testBoundedDeduplicationSetEvictsOldestEntriesFIFO() {
        var dedup = BoundedDeduplicationSet<String>(capacity: 3)
        XCTAssertTrue(dedup.insert("a"))
        XCTAssertTrue(dedup.insert("b"))
        XCTAssertTrue(dedup.insert("c"))
        XCTAssertFalse(dedup.insert("b"))
        XCTAssertEqual(dedup.count, 3)

        XCTAssertTrue(dedup.insert("d"))
        XCTAssertEqual(dedup.count, 3)
        XCTAssertFalse(dedup.contains("a"))
        XCTAssertTrue(dedup.contains("b"))
        XCTAssertTrue(dedup.contains("c"))
        XCTAssertTrue(dedup.contains("d"))
        XCTAssertTrue(dedup.insert("a"))
    }

    func testHardDenylistBlocksKeywordAtDepthSevenAndBeyond() {
        let evaluator = ApprovalCardEvaluator()
        var nested = AXCandidateNode(
            role: "AXStaticText",
            value: "mailx_outbox_send to external@example.com"
        )
        for level in 0..<7 {
            nested = AXCandidateNode(role: "AXGroup", identifier: "wrapper-\(level)", children: [nested])
        }
        let card = AXCandidateNode(
            role: "AXWindow",
            children: [
                AXCandidateNode(
                    role: "AXGroup",
                    children: [
                        nested,
                        AXCandidateNode(role: "AXButton", title: "Deny", actions: ["AXPress"], buttonRefIndex: 0),
                        AXCandidateNode(role: "AXButton", title: "Allow", actions: ["AXPress"], buttonRefIndex: 1),
                    ]
                )
            ]
        )

        XCTAssertEqual(
            evaluator.evaluate(root: card),
            .blockedByDenylist(matchedKeyword: "mailx_outbox_send")
        )
    }

    func testTruncatedSubtreeFailsClosedWhileVisibleDenylistStillTakesPrecedence() {
        let evaluator = ApprovalCardEvaluator()
        let truncatedCard = AXCandidateNode(
            role: "AXWindow",
            children: [
                AXCandidateNode(
                    role: "AXGroup",
                    children: [
                        AXCandidateNode(role: "AXGroup", value: "safe header", truncated: true),
                        AXCandidateNode(role: "AXButton", title: "Deny", actions: ["AXPress"], buttonRefIndex: 0),
                        AXCandidateNode(role: "AXButton", title: "Allow", actions: ["AXPress"], buttonRefIndex: 1),
                    ]
                )
            ]
        )
        XCTAssertEqual(evaluator.evaluate(root: truncatedCard), .blockedByTruncation)

        let deniedAndTruncated = AXCandidateNode(
            role: "AXWindow",
            children: [
                AXCandidateNode(
                    role: "AXGroup",
                    children: [
                        AXCandidateNode(role: "AXStaticText", value: "rm -rf /", truncated: true),
                        AXCandidateNode(role: "AXButton", title: "Cancel", actions: ["AXPress"], buttonRefIndex: 0),
                        AXCandidateNode(role: "AXButton", title: "Allow", actions: ["AXPress"], buttonRefIndex: 1),
                    ]
                )
            ]
        )
        XCTAssertEqual(
            evaluator.evaluate(root: deniedAndTruncated),
            .blockedByDenylist(matchedKeyword: "rm -rf /")
        )
    }
}
