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
}
