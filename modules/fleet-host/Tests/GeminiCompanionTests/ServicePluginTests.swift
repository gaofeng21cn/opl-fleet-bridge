import BridgePanels
import Foundation
import XCTest

final class ServicePluginTests: XCTestCase {
    func testConfigStoreLoadsValidManifestsAndPersistsOverridesAndSnapshot() throws {
        let home = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: home) }

        let pluginsDir = home.appendingPathComponent(".config/opl-fleet-bridge/plugins", isDirectory: true)
        let bridgeDir = home.appendingPathComponent(".local/state/opl-fleet/bridge", isDirectory: true)
        try FileManager.default.createDirectory(at: pluginsDir, withIntermediateDirectories: true)

        let validJSON = """
        {
          "schema": "opl.fleet.bridge.service_plugin.v1",
          "id": "demo-service",
          "title": "Demo Helper",
          "summary": "Local demo service",
          "category": "personal",
          "enabled_by_default": true,
          "driver": "process",
          "unknown_future_field": "ignored",
          "processes": [
            {
              "name": "worker",
              "executable": "/usr/bin/true",
              "arguments": ["--quiet"],
              "log_path": "~/Library/Logs/demo-service.log"
            }
          ],
          "health": {
            "type": "tcp",
            "endpoints": [
              { "host": "127.0.0.1", "port": 18080, "label": "local" }
            ]
          }
        }
        """
        try validJSON.write(to: pluginsDir.appendingPathComponent("demo-service.json"), atomically: true, encoding: .utf8)
        try "{not-valid-json".write(to: pluginsDir.appendingPathComponent("broken.json"), atomically: true, encoding: .utf8)

        let store = ServicePluginConfigStore(pluginsDirectoryURL: pluginsDir, bridgeStateDirectoryURL: bridgeDir)
        let manifests = store.loadManifests()
        XCTAssertEqual(manifests.count, 1)
        XCTAssertEqual(manifests[0].id, "demo-service")
        XCTAssertEqual(manifests[0].processes.first?.name, "worker")
        XCTAssertEqual(
            ServicePluginConfigStore.expandTilde("~/Library/Logs/demo.log", home: "/Users/example"),
            "/Users/example/Library/Logs/demo.log"
        )

        XCTAssertTrue(store.isEnabled(manifests[0], overrides: [:]))
        try store.writeEnabledOverrides(["demo-service": false])
        let reloaded = store.readEnabledOverrides()
        XCTAssertFalse(store.isEnabled(manifests[0], overrides: reloaded))

        let snapshot = ServicePluginSnapshot(
            bridgePid: 1234,
            plugins: [
                ServicePluginRuntimeStatus(
                    id: "demo-service",
                    title: "Demo Helper",
                    summary: "Local demo service",
                    category: .personal,
                    symbol: "wrench.and.screwdriver",
                    driver: .process,
                    enabled: true,
                    state: .healthy,
                    detail: "PID 42",
                    pids: [42]
                ),
            ]
        )
        try store.writeStatusSnapshot(snapshot)
        let snapshotData = try Data(contentsOf: store.statusSnapshotFileURL)
        let decoded = try JSONDecoder.iso8601Decoder().decode(ServicePluginSnapshot.self, from: snapshotData)
        XCTAssertEqual(decoded.bridgePid, 1234)
        XCTAssertEqual(decoded.plugins.first?.id, "demo-service")
        XCTAssertEqual(decoded.plugins.first?.state, .healthy)
    }

    func testElectionIncludesServicesTabAndPropagatesOnlyEnabledWarnings() {
        let baseState = FleetBridgeElection.evaluate(selfSlot: .bridge, slots: [:])
        XCTAssertFalse(baseState.availableTabs.contains(.services))
        XCTAssertFalse(baseState.hasAttentionWarning)

        let healthyPlugin = ServicePluginRuntimeStatus(
            id: "demo-ok",
            title: "Demo OK",
            summary: "Healthy",
            category: .personal,
            symbol: "wrench.and.screwdriver",
            driver: .process,
            enabled: true,
            state: .healthy,
            detail: "PID 10"
        )
        let healthyState = FleetBridgeElection.evaluate(
            selfSlot: .bridge,
            slots: [:],
            servicePlugins: [healthyPlugin]
        )
        XCTAssertTrue(healthyState.availableTabs.contains(.services))
        XCTAssertFalse(healthyState.hasAttentionWarning)

        let disabledBrokenPlugin = ServicePluginRuntimeStatus(
            id: "demo-off",
            title: "Demo Off",
            summary: "Stopped",
            category: .personal,
            symbol: "wrench.and.screwdriver",
            driver: .process,
            enabled: false,
            state: .failed,
            detail: "Stopped"
        )
        let disabledState = FleetBridgeElection.evaluate(
            selfSlot: .bridge,
            slots: [:],
            servicePlugins: [healthyPlugin, disabledBrokenPlugin]
        )
        XCTAssertFalse(disabledState.hasAttentionWarning)

        let failedPlugin = ServicePluginRuntimeStatus(
            id: "demo-bad",
            title: "Demo Bad",
            summary: "Failed",
            category: .daemon,
            symbol: "bolt.horizontal.circle",
            driver: .launchd,
            enabled: true,
            state: .failed,
            detail: "exit 1"
        )
        let warningState = FleetBridgeElection.evaluate(
            selfSlot: .bridge,
            slots: [:],
            servicePlugins: [healthyPlugin, failedPlugin]
        )
        XCTAssertTrue(warningState.hasAttentionWarning)
    }
}

private extension JSONDecoder {
    static func iso8601Decoder() -> JSONDecoder {
        let d = JSONDecoder()
        d.dateDecodingStrategy = .iso8601
        return d
    }
}
