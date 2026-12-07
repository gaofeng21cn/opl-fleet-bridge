import BridgePanels
import Foundation
import XCTest

final class FleetBridgePreferencesTests: XCTestCase {
    private final class MarkerFileManager: FileManager, @unchecked Sendable {
        var marker: String?

        override func fileExists(atPath path: String) -> Bool {
            path == marker
        }
    }

    func testFirstRunEnablesFleetHostOnlyForExistingFleetOrExplicitOverride() throws {
        let home = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        let environment = ["HOME": home.path]
        let fm = MarkerFileManager()
        let bus = FleetBridgeBus(baseDirectoryURL: home.appendingPathComponent("bridge"))
        let base: Set<FleetBridgePluginID> = [.pulseFuel, .fleetLink, .gateway]
        let all = base.union([.fleetHost])

        XCTAssertEqual(bus.readPreferences(environment: environment, fileManager: fm).enabledPlugins, base)
        let markers = [
            ".local/state/opl-flow/fleet",
            ".local/state/opl-fleet/host/daemon.json",
            "workspace/opl-instance-gaofeng/fleet/nodes.json",
        ].map { home.appendingPathComponent($0).path } + ["/tmp/opl-gemini-companion/daemon.json"]
        for marker in markers {
            fm.marker = marker
            XCTAssertEqual(bus.readPreferences(environment: environment, fileManager: fm).enabledPlugins, all, marker)
        }
        fm.marker = nil
        XCTAssertEqual(bus.readPreferences(
            environment: ["HOME": home.path, "OPL_FLEET_BRIDGE_ENABLE_HOST": "1"], fileManager: fm
        ).enabledPlugins, all)
    }

    func testSavedPluginSelectionWinsOverFirstRunDetection() throws {
        let home = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: home) }
        let bus = FleetBridgeBus(baseDirectoryURL: home.appendingPathComponent("bridge"))
        let fm = MarkerFileManager()

        try bus.writePreferences(FleetBridgePreferences(enabledPlugins: []))
        XCTAssertEqual(bus.readPreferences(
            environment: ["HOME": home.path, "OPL_FLEET_BRIDGE_ENABLE_HOST": "1"], fileManager: fm
        ).enabledPlugins, [])

        try bus.writePreferences(FleetBridgePreferences(enabledPlugins: [.fleetHost]))
        XCTAssertEqual(bus.readPreferences(environment: ["HOME": home.path], fileManager: fm).enabledPlugins, [.fleetHost])
    }
}
