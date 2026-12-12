import BridgePanels
import Foundation
import XCTest

@testable import GeminiCompanion

final class FleetBridgeRuntimeTests: XCTestCase {
    @MainActor
    func testActionHandlerHoldsClaimAcrossSuspensionAndSuppressesRedelivery() async throws {
        let directory = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: directory) }
        let owner = FleetBridgeBus(baseDirectoryURL: directory)
        let competing = FleetBridgeBus(baseDirectoryURL: directory)
        let original = FleetBridgeActionCommand(targetSlot: .link, action: "create_pairing")
        try owner.enqueueAction(original)
        var attempts = 0
        let result = try await owner.processActions(for: .link) { action in
            attempts += 1
            XCTAssertEqual(action.id, original.id)
            try competing.enqueueAction(original)
            await Task.yield()
            let rival = competing.consumeActions(for: .link, pidChecker: { _ in false }) { _ in
                XCTFail("A second owner took an active command")
            }
            XCTAssertTrue(rival.isEmpty)
        }
        XCTAssertEqual(result, 1)
        XCTAssertEqual(attempts, 1)
        try owner.enqueueAction(original)
        let replay = await competing.processActions(for: .link) { _ in XCTFail("Late duplicate executed") }
        XCTAssertEqual(replay, 0)
        XCTAssertFalse(owner.hasPendingActions(for: .link))
    }

    @MainActor
    func testHostProjectsFlowAttentionAndBridgeRespectsPluginPreference() throws {
        let host = OPLGeminiCompanionMenuDelegate()
        for (needsAction, blocked) in [(2, 0), (0, 3), (0, 0)] {
            let json = """
            {"flow_attention":{"needs_action_count":\(needsAction),"blocked_count":\(blocked)}}
            """
            let dto = try JSONDecoder().decode(DaemonFleetBridgeDTO.self, from: Data(json.utf8))
            let payload = host.buildHostSlotPayload(from: StatusSnapshot(
                meta: nil, alive: true, tokenPresent: true, isAppHosted: true, fdaGranted: true,
                desktopDriver: .missing, runningCount: 0, recentJobs: [], fleetBridge: dto, lastError: nil
            ))
            XCTAssertEqual(payload.flowNeedsActionCount, needsAction)
            XCTAssertEqual(payload.flowBlockedCount, blocked)

            let slots: [FleetBridgeSlotID: FleetBridgeSlotEnvelope] = [
                .host: FleetBridgeSlotEnvelope(slotId: .host, appName: "Host", host: payload),
            ]
            XCTAssertEqual(FleetBridgeElection.evaluate(selfSlot: .bridge, slots: slots).hasAttentionWarning,
                           needsAction > 0 || blocked > 0)
            XCTAssertFalse(FleetBridgeElection.evaluate(selfSlot: .bridge, slots: slots, enabledPlugins: [.fleetLink])
                .hasAttentionWarning)
        }
    }

    @MainActor
    func testHostFdaWarningMessageMatchesRuntimeMode() {
        XCTAssertEqual(
            FleetBridgeRuntime.fdaWarningMessage(embedded: true),
            "建议为 OPL Fleet Bridge 授予完全磁盘访问权限"
        )
        XCTAssertEqual(
            FleetBridgeRuntime.fdaWarningMessage(embedded: false),
            "建议为 OPL Fleet Host 授予完全磁盘访问权限"
        )
        let host = OPLGeminiCompanionMenuDelegate()
        let missingFdaPayload = host.buildHostSlotPayload(from: StatusSnapshot(
            meta: nil, alive: true, tokenPresent: true, isAppHosted: true, fdaGranted: false,
            desktopDriver: .missing, runningCount: 0, recentJobs: [], fleetBridge: nil, lastError: nil
        ))
        XCTAssertFalse(missingFdaPayload.fdaGranted)
        XCTAssertEqual(missingFdaPayload.lastError, FleetBridgeRuntime.fdaWarningMessage())
    }

    func testHelperBundlePathRecognitionAndHelpersDirectoryResolution() {
        let bridgeRoot = "/Applications/OPL Fleet Bridge.app"
        let bundledHostExec = URL(
            fileURLWithPath: "\(bridgeRoot)/Contents/Helpers/OPL Fleet Host.app/Contents/MacOS/OPLFleetHostPlugin"
        )
        let flatHostExec = URL(
            fileURLWithPath: "\(bridgeRoot)/Contents/Helpers/OPLFleetHostPlugin"
        )
        let topLevelExec = URL(
            fileURLWithPath: "/Applications/OPL Fleet Host.app/Contents/MacOS/GeminiCompanion"
        )

        XCTAssertEqual(
            FleetBridgeRuntime.enclosingBridgeHelpersDirectory(for: bundledHostExec)?.path,
            "\(bridgeRoot)/Contents/Helpers"
        )
        XCTAssertEqual(
            FleetBridgeRuntime.enclosingBridgeHelpersDirectory(for: flatHostExec)?.path,
            "\(bridgeRoot)/Contents/Helpers"
        )
        XCTAssertNil(FleetBridgeRuntime.enclosingBridgeHelpersDirectory(for: topLevelExec))

        XCTAssertTrue(FleetBridgeRuntime.isRecognizedHelperExecutablePath(
            bundledHostExec.path,
            executableName: "OPLFleetHostPlugin",
            helperBundleName: "OPL Fleet Host.app"
        ))
        XCTAssertTrue(FleetBridgeRuntime.isRecognizedHelperExecutablePath(
            flatHostExec.path,
            executableName: "OPLFleetHostPlugin",
            helperBundleName: "OPL Fleet Host.app"
        ))
        XCTAssertFalse(FleetBridgeRuntime.isRecognizedHelperExecutablePath(
            topLevelExec.path,
            executableName: "OPLFleetHostPlugin",
            helperBundleName: "OPL Fleet Host.app"
        ))
    }

    func testUpgradePathRecognitionPreservesIndependentHost() {
        let installed = FleetBridgeRuntime.installedBundlePath
        let staged = "/Applications/.opl-fleet-bridge.p27U79/previous.app"
        for relative in [
            "/Contents/Helpers/OPLFleetHostPlugin",
            "/Contents/Helpers/OPL Fleet Host.app/Contents/MacOS/OPLFleetHostPlugin",
        ] {
            XCTAssertFalse(FleetBridgeRuntime.isOutdatedUpgradePath(installed + relative, bundlePath: installed))
            XCTAssertTrue(FleetBridgeRuntime.isOutdatedUpgradePath(staged + relative, bundlePath: installed))
            XCTAssertTrue(FleetBridgeRuntime.isOutdatedUpgradePath(staged + relative, bundlePath: "/tmp/Bridge.app"))
            XCTAssertTrue(FleetBridgeRuntime.isOutdatedUpgradePath("/tmp/previous.app" + relative, bundlePath: installed))
            XCTAssertTrue(FleetBridgeRuntime.isOutdatedUpgradePath("/Volumes/Backup/Bridge.app" + relative, bundlePath: installed))
            XCTAssertFalse(FleetBridgeRuntime.isOutdatedUpgradePath("/tmp/Bridge.app" + relative, bundlePath: "/tmp/Bridge.app"))
        }
        XCTAssertFalse(FleetBridgeRuntime.isOutdatedUpgradePath(
            FleetBridgeRuntime.legacyHostPath + "Resources/companion/src/agent-daemon.ts", bundlePath: installed
        ))
    }

    func testProcessInspectionReadsCurrentExecutableAndArgv() {
        XCTAssertEqual(FleetBridgeRuntime.arguments(pid: getpid()), CommandLine.arguments)
        XCTAssertEqual(FleetBridgeRuntime.executablePath(pid: getpid()).map { URL(fileURLWithPath: $0).lastPathComponent },
                       URL(fileURLWithPath: CommandLine.arguments[0]).lastPathComponent)
        XCTAssertNil(FleetBridgeRuntime.executablePath(pid: 0))
    }

    func testFullDiskAccessProbeChecksSystemAndUserTccPaths() throws {
        XCTAssertEqual(
            FleetBridgeRuntime.fullDiskAccessProbePaths(homeDirectory: "/Users/example"),
            [
                "/Library/Application Support/com.apple.TCC/TCC.db",
                "/Users/example/Library/Application Support/com.apple.TCC/TCC.db",
            ]
        )

        let tempDir = FileManager.default.temporaryDirectory
            .appendingPathComponent("opl-fda-probe-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: tempDir, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: tempDir) }

        let readablePath = tempDir.appendingPathComponent("TCC.db").path
        let missingPath = tempDir.appendingPathComponent("missing/TCC.db").path
        XCTAssertTrue(FileManager.default.createFile(atPath: readablePath, contents: Data("tcc".utf8)))

        XCTAssertTrue(FleetBridgeRuntime.hasFullDiskAccess(probePaths: [missingPath, readablePath]))
        XCTAssertTrue(FleetBridgeRuntime.hasFullDiskAccess(probePaths: [readablePath, missingPath]))
        XCTAssertFalse(FleetBridgeRuntime.hasFullDiskAccess(probePaths: [missingPath]))
    }

    func testMacOSInfoPlistsDeclareSparkleLocalization() throws {
        let repoRoot = URL(fileURLWithPath: #filePath)
            .deletingLastPathComponent()
            .deletingLastPathComponent()
            .deletingLastPathComponent()
            .deletingLastPathComponent()
            .deletingLastPathComponent()
        let relativePaths = [
            "macos/Resources/Info.plist",
            "macos/Resources/GatewayInfo.plist",
            "macos/Resources/HostHelperInfo.plist",
            "macos/Resources/FleetLinkHelperInfo.plist",
            "macos/Resources/PulseFuelHelperInfo.plist",
            "modules/fleet-host/Resources/Info.plist",
            "modules/pulse-fuel/Resources/Info.plist",
            "modules/fleet-link/Resources/OPLFleetLinkMenuBar/Info.plist",
        ]
        let expectedLocalizations = Set(["zh-Hans", "zh_CN", "zh-Hant", "zh_TW", "zh_HK", "en"])

        for relativePath in relativePaths {
            let plistURL = repoRoot.appendingPathComponent(relativePath)
            let data = try Data(contentsOf: plistURL)
            let raw = try PropertyListSerialization.propertyList(from: data, format: nil)
            let plist = try XCTUnwrap(raw as? [String: Any], relativePath)

            XCTAssertEqual(plist["CFBundleDevelopmentRegion"] as? String, "zh-Hans", relativePath)
            XCTAssertEqual(plist["CFBundleAllowMixedLocalizations"] as? Bool, true, relativePath)
            let localizations = try XCTUnwrap(plist["CFBundleLocalizations"] as? [String], relativePath)
            XCTAssertTrue(expectedLocalizations.isSubset(of: Set(localizations)), relativePath)
            let preferred = Bundle.preferredLocalizations(
                from: localizations,
                forPreferences: ["zh-Hans-CN", "en-CN"]
            )
            XCTAssertTrue(
                preferred.first == "zh_CN" || preferred.first == "zh-Hans",
                "\(relativePath) resolved \(preferred)"
            )
        }
    }

    func testGatewayAgentRoutingBadgeTitlesUseTitleCaseGroupNames() {
        let targets = ["unknown", "crommacode", "dsh", "claude", "agy", "codex"].map {
            GatewayAgentRoutingItem(
                targetId: $0,
                displayName: $0,
                installed: true,
                gatewayActive: true,
                routingTitle: ""
            )
        }
        let ordered = GatewayAgentRoutingItem.displayOrder(targets)
        XCTAssertEqual(
            ordered.map(\.routingBadgeTitle),
            ["Codex", "Gemini", "Claude", "DeepSeek", "Gemini · DeepSeek", "已托管"]
        )
        XCTAssertEqual(
            GatewayAgentRoutingItem(
                targetId: "codex", displayName: "Codex CLI", installed: false, gatewayActive: false, routingTitle: ""
            ).routingBadgeTitle,
            "未安装"
        )
        XCTAssertEqual(
            GatewayAgentRoutingItem(
                targetId: "agy", displayName: "Antigravity (AGY)", installed: true, gatewayActive: false, routingTitle: ""
            ).routingBadgeTitle,
            "直连本地"
        )
    }

    func testUnifiedOnboardingReadinessAndDismissalProjection() {
        let unreadyHost = FleetHostSlotPayload(
            daemonAlive: true,
            fdaGranted: false,
            accessibilityGranted: true,
            geminiInstalled: true,
            geminiMcpConfigured: true,
            geminiConnectorsEnabled: false,
            geminiSkillInstalled: true,
            geminiSandboxExecReady: false
        )
        XCTAssertFalse(unreadyHost.geminiFullyReady)

        let readyHost = FleetHostSlotPayload(
            daemonAlive: true,
            fdaGranted: true,
            accessibilityGranted: true,
            geminiInstalled: true,
            geminiMcpConfigured: true,
            geminiConnectorsEnabled: true,
            geminiSkillInstalled: true,
            geminiSandboxExecReady: true
        )
        XCTAssertTrue(readyHost.geminiFullyReady)

        let gatewayPayload = FleetGatewaySlotPayload(
            signedIn: false,
            localOplReusable: true,
            pending2FA: true
        )
        let slots: [FleetBridgeSlotID: FleetBridgeSlotEnvelope] = [
            .host: FleetBridgeSlotEnvelope(slotId: .host, appName: "Host", host: readyHost),
            .gateway: FleetBridgeSlotEnvelope(slotId: .gateway, appName: "Gateway", gateway: gatewayPayload),
        ]

        var prefs = FleetBridgePreferences()
        prefs.onboardingDismissed = true
        let projected = FleetBridgeElection.evaluate(selfSlot: .bridge, preferences: prefs, slots: slots)
        XCTAssertTrue(projected.onboardingDismissed)
        XCTAssertEqual(projected.hostPayload?.geminiFullyReady, true)
        XCTAssertEqual(projected.hostPayload?.geminiZeroPopupChannelLive, true)
        XCTAssertEqual(projected.hostPayload?.geminiZeroPopupChannelBadgeTitle, "免弹窗通畅")
        XCTAssertEqual(projected.gatewayPayload?.localOplReusable, true)
        XCTAssertEqual(projected.gatewayPayload?.pending2FA, true)

        var offlineDaemonHost = readyHost
        offlineDaemonHost.daemonAlive = false
        XCTAssertTrue(offlineDaemonHost.geminiFullyReady)
        XCTAssertFalse(offlineDaemonHost.geminiZeroPopupChannelLive)
        XCTAssertEqual(offlineDaemonHost.geminiZeroPopupChannelBadgeTitle, "守护离线")

        let prompt = FleetHostSlotPayload.geminiZeroPopupRecommendedPrompt
        XCTAssertTrue(prompt.contains("zero-popup-exec"))
        XCTAssertTrue(prompt.contains("RequiresNetworkAccess: false"))
        XCTAssertTrue(prompt.contains("/tmp/opl-gemini-companion/bin/opl-host-exec"))
    }
}
