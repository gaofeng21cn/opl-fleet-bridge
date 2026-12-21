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

    func testConfigStoreScansMultipleDirectoriesAndDeduplicatesByID() throws {
        let home = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: home) }

        let envURLs = ServicePluginConfigStore.defaultPluginsDirectoryURLs(environment: ["HOME": home.path])
        XCTAssertTrue(envURLs.contains(where: { $0.path.hasSuffix("/.config/opl-fleet-bridge/plugins") }))

        let overrideURLs = ServicePluginConfigStore.defaultPluginsDirectoryURLs(environment: [
            "HOME": home.path,
            "OPL_FLEET_BRIDGE_PLUGINS_DIR": "~/custom-plugins",
        ])
        XCTAssertEqual(overrideURLs.count, 1)
        XCTAssertEqual(overrideURLs[0].path, home.appendingPathComponent("custom-plugins").path)

        let primaryDir = home.appendingPathComponent("primary/plugins", isDirectory: true)
        let fallbackDir = home.appendingPathComponent("fallback/plugins", isDirectory: true)
        let bridgeDir = home.appendingPathComponent("state", isDirectory: true)
        try FileManager.default.createDirectory(at: fallbackDir, withIntermediateDirectories: true)

        func makeJSON(id: String, title: String) -> String {
            """
            {
              "schema": "opl.fleet.bridge.service_plugin.v1",
              "id": "\(id)",
              "title": "\(title)",
              "summary": "Summary",
              "category": "daemon",
              "driver": "launchd",
              "launchd": { "label": "org.example.\(id)" }
            }
            """
        }

        try makeJSON(id: "shared", title: "From Fallback").write(
            to: fallbackDir.appendingPathComponent("shared.json"),
            atomically: true,
            encoding: .utf8
        )
        try makeJSON(id: "beta", title: "Beta").write(
            to: fallbackDir.appendingPathComponent("beta.json"),
            atomically: true,
            encoding: .utf8
        )

        let store = ServicePluginConfigStore(
            pluginsDirectoryURLs: [primaryDir, fallbackDir],
            bridgeStateDirectoryURL: bridgeDir
        )
        XCTAssertEqual(store.preferredPluginsDirectoryURL().standardizedFileURL.path, fallbackDir.standardizedFileURL.path)

        try FileManager.default.createDirectory(at: primaryDir, withIntermediateDirectories: true)
        try makeJSON(id: "shared", title: "From Primary").write(
            to: primaryDir.appendingPathComponent("shared.json"),
            atomically: true,
            encoding: .utf8
        )

        let manifests = store.loadManifests()
        XCTAssertEqual(manifests.map(\.id), ["beta", "shared"])
        XCTAssertEqual(manifests.first(where: { $0.id == "shared" })?.title, "From Primary")
        XCTAssertEqual(store.preferredPluginsDirectoryURL().standardizedFileURL.path, primaryDir.standardizedFileURL.path)
    }

    func testRotateLogFileAndTerminateProcessTreeReapsGrandchild() throws {
        let tmpDir = FileManager.default.temporaryDirectory
            .appendingPathComponent("opl-plugin-tree-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: tmpDir, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: tmpDir) }

        let logFile = tmpDir.appendingPathComponent("worker.log")
        try Data(repeating: 0x41, count: 2048).write(to: logFile)
        EmbeddedLifecycle.rotateLogFileIfNeeded(at: logFile.path, maxBytes: 1024, permissions: 0o644)
        XCTAssertTrue(FileManager.default.fileExists(atPath: "\(logFile.path).1"))
        let freshSize = (try FileManager.default.attributesOfItem(atPath: logFile.path)[.size] as? UInt64) ?? 999
        XCTAssertEqual(freshSize, 0)

        let grandPidFile = tmpDir.appendingPathComponent("grandchild.pid")
        let parent = Process()
        parent.executableURL = URL(fileURLWithPath: "/bin/sh")
        parent.arguments = [
            "-c",
            "trap '' TERM; (/bin/sh -c 'trap \"\" TERM; echo $$ > \"\(grandPidFile.path)\"; sleep 30') & wait",
        ]
        parent.standardOutput = FileHandle.nullDevice
        parent.standardError = FileHandle.nullDevice
        try parent.run()

        let waitDeadline = Date().addingTimeInterval(2.0)
        while !FileManager.default.fileExists(atPath: grandPidFile.path) && Date() < waitDeadline {
            usleep(20_000)
        }
        let grandPidText = try String(contentsOf: grandPidFile, encoding: .utf8)
            .trimmingCharacters(in: .whitespacesAndNewlines)
        let grandPid = try XCTUnwrap(pid_t(grandPidText))
        XCTAssertEqual(kill(grandPid, 0), 0)

        EmbeddedLifecycle.terminateProcessTree(rootPid: parent.processIdentifier, graceSeconds: 0.15)
        parent.waitUntilExit()
        usleep(80_000)
        XCTAssertNotEqual(kill(grandPid, 0), 0, "Grandchild process must be reaped by terminateProcessTree")
    }

    func testProcessReaperMatchesSymlinkedOrphanAndExcludesOwnedAndUnrelatedArguments() throws {
        let tmpDir = FileManager.default.temporaryDirectory
            .appendingPathComponent("opl-reaper-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: tmpDir, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: tmpDir) }

        let binDir = tmpDir.appendingPathComponent(".local/bin", isDirectory: true)
        try FileManager.default.createDirectory(at: binDir, withIntermediateDirectories: true)
        let symlinkSleep = binDir.appendingPathComponent("opl-test-sleep")
        try FileManager.default.createSymbolicLink(atPath: symlinkSleep.path, withDestinationPath: "/bin/sleep")

        let spec = ServicePluginProcessSpec(
            name: "mcp-tunnel",
            executable: "~/.local/bin/opl-test-sleep",
            arguments: ["29"]
        )

        // 1. Spawn a detached orphan (`ppid == 1`) matching `(symlinkSleep, ["29"])`.
        let orphanPidFile = tmpDir.appendingPathComponent("orphan.pid")
        let launcher = Process()
        launcher.executableURL = URL(fileURLWithPath: "/bin/sh")
        launcher.arguments = [
            "-c",
            "\"\(symlinkSleep.path)\" 29 >/dev/null 2>&1 & echo $! > \"\(orphanPidFile.path)\"",
        ]
        try launcher.run()
        launcher.waitUntilExit()

        let orphanPidText = try String(contentsOf: orphanPidFile, encoding: .utf8)
            .trimmingCharacters(in: .whitespacesAndNewlines)
        let orphanPid = try XCTUnwrap(pid_t(orphanPidText))
        defer { _ = kill(orphanPid, SIGKILL) }

        let reparentDeadline = Date().addingTimeInterval(2.0)
        while Date() < reparentDeadline {
            if EmbeddedLifecycle.listUserProcesses().first(where: { $0.pid == orphanPid })?.ppid == 1 {
                break
            }
            usleep(20_000)
        }

        // 2. Spawn an owned process with identical executable + arguments, and an unrelated process with different args.
        let owned = Process()
        owned.executableURL = symlinkSleep
        owned.arguments = ["29"]
        try owned.run()
        defer { if owned.isRunning { owned.terminate() } }

        let differentArgs = Process()
        differentArgs.executableURL = symlinkSleep
        differentArgs.arguments = ["28"]
        try differentArgs.run()
        defer { if differentArgs.isRunning { differentArgs.terminate() } }

        // Startup orphan sweep (`requireOrphanedParent: true`) must catch only the reparented orphan (`ppid == 1`).
        let startupOrphans = ServicePluginProcessReaper.matchingResidualPIDs(
            for: [spec],
            home: tmpDir.path,
            ownedRootPIDs: [owned.processIdentifier],
            requireOrphanedParent: true
        )
        XCTAssertEqual(startupOrphans, [orphanPid])

        // Explicit restart sweep (`requireOrphanedParent: false`) must catch any unowned matching process
        // while strictly excluding `owned` and `differentArgs`.
        let restartResiduals = ServicePluginProcessReaper.matchingResidualPIDs(
            for: [spec],
            home: tmpDir.path,
            ownedRootPIDs: [owned.processIdentifier],
            requireOrphanedParent: false
        )
        XCTAssertEqual(restartResiduals, [orphanPid])
        XCTAssertFalse(restartResiduals.contains(owned.processIdentifier))
        XCTAssertFalse(restartResiduals.contains(differentArgs.processIdentifier))

        EmbeddedLifecycle.terminateProcessTree(rootPid: orphanPid, graceSeconds: 0.2)
        let afterReap = ServicePluginProcessReaper.matchingResidualPIDs(
            for: [spec],
            home: tmpDir.path,
            ownedRootPIDs: [owned.processIdentifier],
            requireOrphanedParent: false
        )
        XCTAssertTrue(afterReap.isEmpty)
        XCTAssertTrue(owned.isRunning)
        XCTAssertTrue(differentArgs.isRunning)
    }
}

private extension JSONDecoder {
    static func iso8601Decoder() -> JSONDecoder {
        let d = JSONDecoder()
        d.dateDecodingStrategy = .iso8601
        return d
    }
}
