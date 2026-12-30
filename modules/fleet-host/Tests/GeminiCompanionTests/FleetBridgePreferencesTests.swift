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

    func testFirstRunEnablesFleetHostForExistingFleetOrInstalledAIClients() throws {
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
            ".config/opl-flow/instance.json",
            "workspace/opl-instance-gaofeng/fleet/nodes.json",
            ".gemini",
            ".codex",
            ".claude",
            ".claude.json",
            ".cursor",
        ].map { home.appendingPathComponent($0).path } + [
            "/tmp/opl-gemini-companion/daemon.json",
            "/Applications/Gemini.app",
            "/Applications/Codex.app",
            "/Applications/Claude.app",
            "/Applications/Cursor.app",
        ]
        for marker in markers {
            fm.marker = marker
            XCTAssertEqual(bus.readPreferences(environment: environment, fileManager: fm).enabledPlugins, all, marker)
            XCTAssertEqual(bus.readPreferences(
                environment: ["HOME": home.path, "OPL_FLEET_BRIDGE_ENABLE_HOST": "0"], fileManager: fm
            ).enabledPlugins, base, marker)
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

    func testKeepAwakeModeDefaultsAndForwardCompatibleDecode() throws {
        let home = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: home) }
        let bus = FleetBridgeBus(baseDirectoryURL: home.appendingPathComponent("bridge"))

        XCTAssertEqual(FleetBridgePreferences().keepAwakeMode, .onDemand)

        // Legacy JSON missing keepAwakeMode decodes cleanly to .onDemand.
        let legacyJSON = #"{"schema":"opl_fleet_bridge_preferences.v1","cooperationEnabled":true}"#.data(using: .utf8)!
        let decoded = try JSONDecoder().decode(FleetBridgePreferences.self, from: legacyJSON)
        XCTAssertEqual(decoded.keepAwakeMode, .onDemand)

        try bus.writePreferences(FleetBridgePreferences(keepAwakeMode: .whilePluggedIn))
        XCTAssertEqual(bus.readPreferences().keepAwakeMode, .whilePluggedIn)

        try bus.writePreferences(FleetBridgePreferences(keepAwakeMode: .onDemand))
        XCTAssertEqual(bus.readPreferences().keepAwakeMode, .onDemand)
    }
}
