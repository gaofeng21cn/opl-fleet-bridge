import BridgePanels
import Foundation
import XCTest

@testable import GeminiCompanion

final class FleetBridgeRuntimeTests: XCTestCase {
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

    func testUpgradePathRecognitionPreservesIndependentHost() {
        let installed = FleetBridgeRuntime.installedBundlePath
        let staged = "/Applications/.opl-fleet-bridge.p27U79/previous.app"
        let relative = "/Contents/Helpers/OPLFleetHostPlugin"
        XCTAssertFalse(FleetBridgeRuntime.isOutdatedUpgradePath(installed + relative, bundlePath: installed))
        XCTAssertTrue(FleetBridgeRuntime.isOutdatedUpgradePath(staged + relative, bundlePath: installed))
        XCTAssertTrue(FleetBridgeRuntime.isOutdatedUpgradePath(staged + relative, bundlePath: "/tmp/Bridge.app"))
        XCTAssertTrue(FleetBridgeRuntime.isOutdatedUpgradePath("/tmp/previous.app" + relative, bundlePath: installed))
        XCTAssertTrue(FleetBridgeRuntime.isOutdatedUpgradePath("/Volumes/Backup/Bridge.app" + relative, bundlePath: installed))
        XCTAssertFalse(FleetBridgeRuntime.isOutdatedUpgradePath(
            FleetBridgeRuntime.legacyHostPath + "Resources/companion/src/agent-daemon.ts", bundlePath: installed
        ))
        XCTAssertFalse(FleetBridgeRuntime.isOutdatedUpgradePath("/tmp/Bridge.app" + relative, bundlePath: "/tmp/Bridge.app"))
    }

    func testProcessInspectionReadsCurrentExecutableAndArgv() {
        XCTAssertEqual(FleetBridgeRuntime.arguments(pid: getpid()), CommandLine.arguments)
        XCTAssertEqual(FleetBridgeRuntime.executablePath(pid: getpid()).map { URL(fileURLWithPath: $0).lastPathComponent },
                       URL(fileURLWithPath: CommandLine.arguments[0]).lastPathComponent)
        XCTAssertNil(FleetBridgeRuntime.executablePath(pid: 0))
    }
}
