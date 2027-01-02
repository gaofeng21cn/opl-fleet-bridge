#if os(macOS)
import AppKit
import BridgePanels
import SwiftUI
import XCTest
@testable import OPLFleetLinkMenuBar

final class MenuBarStateTests: XCTestCase {
    @MainActor
    func testRefreshFailureKeepsLastSnapshotUntilFourConsecutiveFailures() {
        XCTAssertFalse(MenuBarStore.shouldClearStatusAfterRefreshFailure(consecutiveFailures: 1, isStartingHost: false))
        XCTAssertFalse(MenuBarStore.shouldClearStatusAfterRefreshFailure(consecutiveFailures: 2, isStartingHost: false))
        XCTAssertFalse(MenuBarStore.shouldClearStatusAfterRefreshFailure(consecutiveFailures: 3, isStartingHost: false))
        XCTAssertTrue(MenuBarStore.shouldClearStatusAfterRefreshFailure(consecutiveFailures: 4, isStartingHost: false))
        XCTAssertFalse(MenuBarStore.shouldClearStatusAfterRefreshFailure(consecutiveFailures: 4, isStartingHost: true))
    }

    func testHostAutoRestartPolicyBackoffAndGating() {
        XCTAssertEqual(HostAutoRestartPolicy.backoffSeconds, [2, 5, 10, 20, 30])
        XCTAssertEqual(HostAutoRestartPolicy.delay(forAttempt: 0), 2)
        XCTAssertEqual(HostAutoRestartPolicy.delay(forAttempt: 1), 2)
        XCTAssertEqual(HostAutoRestartPolicy.delay(forAttempt: 2), 5)
        XCTAssertEqual(HostAutoRestartPolicy.delay(forAttempt: 3), 10)
        XCTAssertEqual(HostAutoRestartPolicy.delay(forAttempt: 4), 20)
        XCTAssertEqual(HostAutoRestartPolicy.delay(forAttempt: 5), 30)
        XCTAssertEqual(HostAutoRestartPolicy.delay(forAttempt: 9), 30)

        let now = Date(timeIntervalSince1970: 1_000)
        XCTAssertTrue(HostAutoRestartPolicy.shouldAttemptAutoRestart(
            autoStart: true, isStartingHost: false, isMutating: false, isStopping: false,
            consecutiveRefreshFailures: 0, embeddedProcessExited: true, now: now, nextAllowedAttemptAt: nil
        ))
        XCTAssertFalse(HostAutoRestartPolicy.shouldAttemptAutoRestart(
            autoStart: true, isStartingHost: false, isMutating: false, isStopping: false,
            consecutiveRefreshFailures: 1, embeddedProcessExited: false, now: now, nextAllowedAttemptAt: nil
        ))
        XCTAssertTrue(HostAutoRestartPolicy.shouldAttemptAutoRestart(
            autoStart: true, isStartingHost: false, isMutating: false, isStopping: false,
            consecutiveRefreshFailures: 2, embeddedProcessExited: false, now: now, nextAllowedAttemptAt: nil
        ))
        XCTAssertFalse(HostAutoRestartPolicy.shouldAttemptAutoRestart(
            autoStart: false, isStartingHost: false, isMutating: false, isStopping: false,
            consecutiveRefreshFailures: 3, embeddedProcessExited: true, now: now, nextAllowedAttemptAt: nil
        ))
        XCTAssertFalse(HostAutoRestartPolicy.shouldAttemptAutoRestart(
            autoStart: true, isStartingHost: true, isMutating: false, isStopping: false,
            consecutiveRefreshFailures: 3, embeddedProcessExited: true, now: now, nextAllowedAttemptAt: nil
        ))
        XCTAssertFalse(HostAutoRestartPolicy.shouldAttemptAutoRestart(
            autoStart: true, isStartingHost: false, isMutating: true, isStopping: false,
            consecutiveRefreshFailures: 3, embeddedProcessExited: true, now: now, nextAllowedAttemptAt: nil
        ))
        XCTAssertFalse(HostAutoRestartPolicy.shouldAttemptAutoRestart(
            autoStart: true, isStartingHost: false, isMutating: false, isStopping: true,
            consecutiveRefreshFailures: 3, embeddedProcessExited: true, now: now, nextAllowedAttemptAt: nil
        ))
        XCTAssertFalse(HostAutoRestartPolicy.shouldAttemptAutoRestart(
            autoStart: true, isStartingHost: false, isMutating: false, isStopping: false,
            consecutiveRefreshFailures: 3, embeddedProcessExited: true, now: now,
            nextAllowedAttemptAt: now.addingTimeInterval(2)
        ))
    }

    func testVisualModeDistinguishesStandalonePausedAttentionAndAppCooperation() {
        let baseConfig = HostConfigState(
            remoteEnabled: true,
            enabledHarnesses: ["codex"],
            relayOrigin: "https://link.medopl.com",
            singleIconCooperation: true,
            accountEmail: "dev@medopl.com"
        )
        let baseAccount = HostAccountStatus(signedIn: true, email: "dev@medopl.com", credentialFilePresent: true, oplCliAvailable: false)
        let service = HostServiceState(installed: false, active: false)

        func makeStatus(
            remoteEnabled: Bool = true,
            relayStatus: String = "ready",
            singleIcon: Bool = true,
            appConnected: Bool = false,
            runningCount: Int = 0
        ) -> HostStatusSnapshot {
            HostStatusSnapshot(
                running: true,
                ready: true,
                pid: 123,
                dataDir: "/tmp/opl-link-test",
                appVersion: nil,
                appBuild: nil,
                hostName: "Mac mini",
                direct: nil,
                remoteEnabled: remoteEnabled,
                relay: HostRelayStatus(origin: "https://link.medopl.com", status: relayStatus, enabled: remoteEnabled, reasonCode: nil, credentialFilePresent: true),
                config: HostConfigState(
                    remoteEnabled: remoteEnabled,
                    enabledHarnesses: baseConfig.enabledHarnesses,
                    relayOrigin: baseConfig.relayOrigin,
                    singleIconCooperation: singleIcon,
                    accountEmail: baseConfig.accountEmail
                ),
                account: baseAccount,
                pairedDevices: 1,
                devices: [],
                harnesses: [],
                service: service,
                menuBar: nil,
                oplApp: HostOplAppSummary(connected: appConnected, runningCount: runningCount, windowVisible: true, recentThreads: [], pid: appConnected ? 456 : nil)
            )
        }

        XCTAssertEqual(MenuBarStatusLogic.deriveVisualMode(status: nil, isStarting: true, lastError: nil), .linkConnecting)
        XCTAssertEqual(MenuBarStatusLogic.deriveVisualMode(status: nil, isStarting: false, lastError: "failed"), .linkAttention)
        XCTAssertEqual(MenuBarStatusLogic.deriveVisualMode(status: makeStatus(), isStarting: false, lastError: nil), .linkOnlyReady)
        XCTAssertEqual(MenuBarStatusLogic.deriveVisualMode(status: makeStatus(relayStatus: "account_required"), isStarting: false, lastError: nil), .linkAttention)
        XCTAssertEqual(MenuBarStatusLogic.deriveVisualMode(status: makeStatus(remoteEnabled: false, relayStatus: "disabled"), isStarting: false, lastError: nil), .linkPaused)
        XCTAssertEqual(MenuBarStatusLogic.deriveVisualMode(status: makeStatus(appConnected: true, runningCount: 2), isStarting: false, lastError: nil), .appAndLinkActive)
        XCTAssertEqual(MenuBarStatusLogic.deriveVisualMode(status: makeStatus(remoteEnabled: false, relayStatus: "disabled", appConnected: true), isStarting: false, lastError: nil), .appActiveLinkPaused)
        // When user disables singleIconCooperation, OPL Link keeps Link-only icon even if OPL App is open.
        XCTAssertEqual(MenuBarStatusLogic.deriveVisualMode(status: makeStatus(singleIcon: false, appConnected: true), isStarting: false, lastError: nil), .linkOnlyReady)
    }

    func testMenuBarIconRendererProducesCrispTemplateImagesForAllModes() {
        let modes: [MenuBarVisualMode] = [
            .linkOnlyReady,
            .linkConnecting,
            .linkPaused,
            .linkAttention,
            .appAndLinkActive,
            .appActiveLinkPaused,
        ]
        for mode in modes {
            let image = MenuBarIconRenderer.render(mode: mode)
            XCTAssertTrue(image.isTemplate)
            XCTAssertEqual(image.size, NSSize(width: 18, height: 18))
            XCTAssertNotNil(image.tiffRepresentation)
        }
    }

    func testRecentThreadDisplayTitleFallsBackBetweenTitlePreviewAndNeverLeaksUUID() throws {
        let json = """
        [
          { "id": "t1", "title": "Primary Title", "status": "running" },
          { "id": "t2", "name": "Studio Name", "status": "active" },
          { "id": "01a243ec-eef7-75e0-940d-37eb60e01e97", "title": "01a243ec-eef7-75e0-940d-37eb60e01e97", "preview": "用户：OPL Link 菜单标题优化\\n第二行说明", "status": "idle" },
          { "id": "01a24419-36f3-79c1-b9ad-8ce4fc25bda8", "workspace": "/Users/gaofeng/workspace/opl-link", "status": "idle" },
          { "id": "01a2441d-ec33-78d1-bd28-b5b2b6de1bdc", "status": "idle" }
        ]
        """.data(using: .utf8)!
        let decoded = try JSONDecoder().decode([HostRecentThread].self, from: json)
        XCTAssertEqual(decoded[0].displayTitle, "Primary Title")
        XCTAssertTrue(decoded[0].isRunning)
        XCTAssertEqual(decoded[1].displayTitle, "Studio Name")
        XCTAssertTrue(decoded[1].isRunning)
        XCTAssertEqual(decoded[2].displayTitle, "OPL Link 菜单标题优化")
        XCTAssertFalse(decoded[2].isRunning)
        XCTAssertEqual(decoded[3].displayTitle, "新对话 · opl-link")
        XCTAssertEqual(decoded[4].displayTitle, "新对话")
    }

    func testDecodesLiveAndOfflineHostStatusSnapshots() throws {
        let liveJSON = """
        {
          "running": true,
          "ready": true,
          "pid": 19054,
          "appVersion": "0.2.0",
          "appBuild": "2",
          "dataDir": "/tmp/opl-link-e2e",
          "cwd": "/Users/gaofeng/workspace/opl-link",
          "hostName": "Test MacBook",
          "direct": "http://127.0.0.1:57849/",
          "remoteEnabled": false,
          "relay": {"origin": "https://link.medopl.com", "status": "disabled", "enabled": false},
          "config": {
            "schema": "opl_link_host_config.v1",
            "relayOrigin": "https://link.medopl.com",
            "enabledHarnesses": ["codex", "dsh"],
            "remoteEnabled": true,
            "singleIconCooperation": true
          },
          "account": {"signedIn": false, "credentialFilePresent": false, "oplCliAvailable": true},
          "pairedDevices": 0,
          "devices": [],
          "harnesses": [
            {"id": "codex", "kind": "codex", "name": "Codex", "mode": "readwrite", "online": true, "statusDetail": "App-server stdio", "capabilities": ["listThreads"], "enabled": true},
            {"id": "antigravity-desktop", "kind": "antigravity", "name": "Antigravity 桌面", "mode": "readonly", "online": false, "statusDetail": "Disabled in host settings", "capabilities": ["listThreads"], "enabled": false}
          ],
          "service": {"file": "/Users/example/Library/LaunchAgents/com.onepersonlab.link-host.plist", "installed": false, "active": false},
          "menuBar": {"active": true, "singleIconCooperation": true, "hidden": false, "pid": 19053},
          "oplApp": {"connected": true, "runningCount": 2, "windowVisible": true, "recentThreads": [{"id": "th-1", "title": "Live App Task", "name": "Live App Task", "status": "running"}], "pid": 19053}
        }
        """.data(using: .utf8)!
        let live = try JSONDecoder().decode(HostStatusSnapshot.self, from: liveJSON)
        XCTAssertTrue(live.running)
        XCTAssertEqual(live.appVersion, "0.2.0")
        XCTAssertEqual(live.appBuild, "2")
        XCTAssertEqual(live.hostName, "Test MacBook")
        XCTAssertTrue(live.config.singleIconCooperation)
        XCTAssertEqual(live.harnesses.count, 2)
        XCTAssertFalse(live.harnesses[1].isEnabled)
        XCTAssertEqual(live.menuBar?.active, true)
        XCTAssertEqual(live.oplApp?.connected, true)
        XCTAssertEqual(live.oplApp?.recentThreads.first?.displayTitle, "Live App Task")
        XCTAssertEqual(
            MenuBarStatusLogic.deriveVisualMode(status: live, isStarting: false, lastError: nil),
            .appActiveLinkPaused
        )

        let offlineJSON = """
        {
          "running": false,
          "ready": false,
          "dataDir": "/tmp/opl-link-offline",
          "hostName": "Mac mini",
          "direct": null,
          "remoteEnabled": true,
          "config": {
            "relayOrigin": "https://link.medopl.com",
            "enabledHarnesses": ["codex"],
            "remoteEnabled": true,
            "singleIconCooperation": true
          },
          "service": {"installed": false, "active": false},
          "account": {"signedIn": false, "credentialFilePresent": false, "oplCliAvailable": false},
          "relay": {"origin": "https://link.medopl.com", "status": "stopped", "enabled": true, "credentialFilePresent": false},
          "pairedDevices": 0,
          "devices": [],
          "harnesses": []
        }
        """.data(using: .utf8)!
        let offline = try JSONDecoder().decode(HostStatusSnapshot.self, from: offlineJSON)
        XCTAssertFalse(offline.running)
        XCTAssertNil(offline.appVersion)
        XCTAssertNil(offline.appBuild)
        XCTAssertNil(offline.oplApp)
        XCTAssertEqual(offline.relay.status, "stopped")
    }

    func testHostUpdateRestartUsesReportedVersionAndBuild() throws {
        func decision(
            version: String?, build: String?, installed: Bool = false, running: Bool = true,
            bundleVersion: String? = "0.2.0", bundleBuild: String? = "2"
        ) throws -> HostProcessSupervisor.UpdateRestart? {
            let json: [String: Any] = [
                "running": running, "dataDir": "/tmp/opl-link-test", "remoteEnabled": false,
                "appVersion": (version as Any?) ?? NSNull(), "appBuild": (build as Any?) ?? NSNull(),
                "relay": ["origin": "https://link.medopl.com", "status": "disabled"],
                "config": ["remoteEnabled": false, "enabledHarnesses": [], "relayOrigin": "https://link.medopl.com",
                           "singleIconCooperation": true],
                "account": ["signedIn": false, "credentialFilePresent": false, "oplCliAvailable": true],
                "pairedDevices": 0, "devices": [], "harnesses": [],
                "service": ["installed": installed, "active": installed],
            ]
            let status = try JSONDecoder().decode(HostStatusSnapshot.self, from: JSONSerialization.data(withJSONObject: json))
            return HostProcessSupervisor.updateRestart(for: status, appVersion: bundleVersion, appBuild: bundleBuild)
        }

        XCTAssertNil(try decision(version: "0.2.0", build: "2"))
        XCTAssertNil(try decision(version: nil, build: nil))
        XCTAssertNil(try decision(version: "0.1.0", build: "1", running: false))
        XCTAssertNil(try decision(version: "0.1.0", build: "1", bundleVersion: nil))
        XCTAssertEqual(try decision(version: "0.2.0", build: "1"), .standalone)
        XCTAssertEqual(try decision(version: "0.1.0", build: nil, installed: true), .service)
    }

    func testBuildDaemonPATHIncludesLocalBinAndDeduplicates() {
        let built = HostProcessSupervisor.buildDaemonPATH(
            nodeBinary: "/Applications/OPL Fleet Link.app/Contents/Resources/runtime/node",
            basePath: "/usr/bin:/bin:/opt/homebrew/bin:/usr/bin",
            homeDirectory: "/Users/example"
        )
        let parts = built.split(separator: ":").map(String.init)
        XCTAssertEqual(parts.first, "/Applications/OPL Fleet Link.app/Contents/Resources/runtime")
        XCTAssertTrue(parts.contains("/Users/example/.local/bin"))
        XCTAssertTrue(parts.contains("/opt/homebrew/bin"))
        XCTAssertTrue(parts.contains("/usr/local/bin"))
        XCTAssertEqual(parts.filter { $0 == "/usr/bin" }.count, 1)
        XCTAssertEqual(parts.filter { $0 == "/opt/homebrew/bin" }.count, 1)
    }

    @MainActor
    func testMenuBarPanelViewHasNonCollapsedFittingSize() {
        let store = MenuBarStore(autoStart: false)
        let host = NSHostingView(rootView: MenuBarPanelView(store: store, updater: AppUpdater(isConfigured: false, canCheckForUpdates: false)))
        let size = host.fittingSize
        XCTAssertGreaterThanOrEqual(size.width, 360)
        XCTAssertGreaterThanOrEqual(size.height, 260)
        XCTAssertLessThanOrEqual(size.height, 640)
    }

    func testDisplayHarnessesUnifiesAntigravityAndUsesDSHName() {
        let items = [
            HostHarnessItem(id: "codex", kind: "codex", name: "Codex", mode: "readwrite", online: true, enabled: true, statusDetail: nil, capabilities: nil),
            HostHarnessItem(id: "claude", kind: "claude", name: "Claude Code", mode: "readwrite", online: true, enabled: true, statusDetail: nil, capabilities: nil),
            HostHarnessItem(id: "antigravity-cli", kind: "antigravity", name: "Antigravity CLI", mode: "readwrite", online: true, enabled: true, statusDetail: nil, capabilities: nil),
            HostHarnessItem(id: "antigravity-desktop", kind: "antigravity", name: "Antigravity 桌面", mode: "readonly", online: true, enabled: true, statusDetail: nil, capabilities: nil),
            HostHarnessItem(id: "dsh", kind: "dsh", name: "OPL DSH", mode: "readwrite", online: false, enabled: true, statusDetail: nil, capabilities: nil),
            HostHarnessItem(id: "gemini", kind: "acp", name: "gemini", mode: "readwrite", online: true, enabled: true, statusDetail: nil, capabilities: nil),
        ]
        let rows = MenuBarStatusLogic.displayHarnesses(from: items)
        XCTAssertEqual(rows.map(\.id), ["codex", "claude", "antigravity", "dsh", "gemini"])
        XCTAssertEqual(rows.map(\.name), ["Codex", "Claude Code", "Antigravity", "DeepSeek Harness", "Gemini CLI"])
        XCTAssertEqual(rows[2].harnessIDs, ["antigravity-cli", "antigravity-desktop"])
        XCTAssertFalse(rows[2].isReadOnly)
        XCTAssertEqual(rows[2].statusLabel, "可远程控制")
        XCTAssertEqual(rows[3].statusLabel, "未检测到 DeepSeek Harness 环境")
        XCTAssertEqual(MenuBarStatusLogic.harnessDisplayName(items[2]), "Antigravity CLI")
        XCTAssertEqual(MenuBarStatusLogic.harnessDisplayName(items[3]), "Antigravity 桌面版")
        XCTAssertEqual(MenuBarStatusLogic.harnessDisplayName(items[4]), "DeepSeek Harness")

        let readOnlyItems = [
            HostHarnessItem(id: "antigravity-cli", kind: "antigravity", name: "Antigravity", mode: "readonly", online: false, enabled: true, statusDetail: nil, capabilities: nil),
            HostHarnessItem(id: "antigravity-desktop", kind: "antigravity", name: "Antigravity", mode: "readonly", online: true, enabled: true, statusDetail: nil, capabilities: nil),
        ]
        let readOnlyRows = MenuBarStatusLogic.displayHarnesses(from: readOnlyItems)
        XCTAssertEqual(readOnlyRows.count, 1)
        XCTAssertTrue(readOnlyRows[0].online)
        XCTAssertTrue(readOnlyRows[0].isReadOnly)
        XCTAssertEqual(readOnlyRows[0].statusLabel, "只读实时监听")
    }

    @MainActor
    func testMenuBarPanelViewHeightTracksContentWithoutFixedFrame() {
        let store = MenuBarStore(autoStart: false)
        let host = NSHostingView(rootView: MenuBarPanelView(store: store, updater: AppUpdater(isConfigured: false, canCheckForUpdates: false)))
        let fittingHeight = host.fittingSize.height
        let intrinsicHeight = host.intrinsicContentSize.height
        XCTAssertGreaterThan(fittingHeight, 0)
        XCTAssertGreaterThan(intrinsicHeight, 0)
        XCTAssertLessThanOrEqual(abs(fittingHeight - intrinsicHeight), 1)

        let withUpdateHost = NSHostingView(rootView: MenuBarPanelView(
            store: store,
            updater: AppUpdater(isConfigured: true, canCheckForUpdates: true, availableUpdateVersion: "0.2.2")
        ))
        XCTAssertGreaterThan(withUpdateHost.fittingSize.height, fittingHeight)
    }

    func testLaunchAgentNeedsReinstallDetectsDriftedNodeOrCli() throws {
        let node = "/Applications/OPL Fleet Link.app/Contents/Resources/runtime/node"
        let cli = "/Applications/OPL Fleet Link.app/Contents/Resources/host/dist/cli.js"

        func plistData(args: [String]) throws -> Data {
            try PropertyListSerialization.data(
                fromPropertyList: ["Label": "com.onepersonlab.link-host", "ProgramArguments": args],
                format: .xml,
                options: 0
            )
        }

        XCTAssertFalse(HostProcessSupervisor.launchAgentNeedsReinstall(
            plistData: try plistData(args: [node, cli, "start", "--data-dir", "/Users/example/.opl-link-host"]),
            expectedNode: node,
            expectedCli: cli
        ))
        XCTAssertTrue(HostProcessSupervisor.launchAgentNeedsReinstall(
            plistData: try plistData(args: ["/opt/homebrew/Cellar/node@24/24.22.3_2/bin/node", cli, "start"]),
            expectedNode: node,
            expectedCli: cli
        ))
        XCTAssertTrue(HostProcessSupervisor.launchAgentNeedsReinstall(
            plistData: try plistData(args: [node, "/tmp/old/host/dist/cli.js", "start"]),
            expectedNode: node,
            expectedCli: cli
        ))
        XCTAssertTrue(HostProcessSupervisor.launchAgentNeedsReinstall(
            plistData: nil,
            expectedNode: node,
            expectedCli: cli
        ))
        XCTAssertTrue(HostProcessSupervisor.launchAgentNeedsReinstall(
            plistData: Data("not-a-plist".utf8),
            expectedNode: node,
            expectedCli: cli
        ))
    }

    func testHostConfigStateEffectiveApprovalModeDefaultsToAutoAndHonorsManual() throws {
        let manualJson = """
        {"remoteEnabled":true,"enabledHarnesses":["codex"],"relayOrigin":"https://link.medopl.com","singleIconCooperation":false,"approvalMode":"manual"}
        """.data(using: .utf8)!
        let manualDecoded = try JSONDecoder().decode(HostConfigState.self, from: manualJson)
        XCTAssertEqual(manualDecoded.effectiveApprovalMode, "manual")

        let legacyJson = """
        {"remoteEnabled":true,"enabledHarnesses":["codex"],"relayOrigin":"https://link.medopl.com","singleIconCooperation":true}
        """.data(using: .utf8)!
        let legacyDecoded = try JSONDecoder().decode(HostConfigState.self, from: legacyJson)
        XCTAssertEqual(legacyDecoded.effectiveApprovalMode, "auto")
    }

    func testHostStatusSnapshotDecodesOptionalDesktopSummary() throws {
        let json = """
        {
          "running": true,
          "dataDir": "/tmp/opl-link-desktop",
          "remoteEnabled": true,
          "relay": {"origin": "https://link.medopl.com", "status": "ready"},
          "config": {"remoteEnabled": true, "enabledHarnesses": ["codex"], "relayOrigin": "https://link.medopl.com", "singleIconCooperation": true, "desktopAutoConfigure": true},
          "account": {"signedIn": true, "credentialFilePresent": true, "oplCliAvailable": true},
          "pairedDevices": 0,
          "devices": [],
          "harnesses": [],
          "service": {"installed": false, "active": false},
          "desktop": {"available": true, "deviceId": "113359853", "serverHost": "desk.medopl.com", "configApplied": true, "tomlApplied": true, "passwordApplied": false, "autoConfigured": true}
        }
        """.data(using: .utf8)!
        let decoded = try JSONDecoder().decode(HostStatusSnapshot.self, from: json)
        XCTAssertEqual(decoded.config.desktopAutoConfigure, true)
        XCTAssertEqual(decoded.desktop?.deviceId, "113359853")
        XCTAssertEqual(decoded.desktop?.configApplied, true)
        XCTAssertEqual(decoded.desktop?.tomlApplied, true)
        XCTAssertEqual(decoded.desktop?.passwordApplied, false)

        let readyDesktopJson = """
        {
          "running": true,
          "dataDir": "/tmp/opl-link-desktop",
          "remoteEnabled": true,
          "relay": {"origin": "https://link.medopl.com", "status": "ready"},
          "config": {"remoteEnabled": true, "enabledHarnesses": ["codex"], "relayOrigin": "https://link.medopl.com", "singleIconCooperation": true, "desktopAutoConfigure": true},
          "account": {"signedIn": true, "credentialFilePresent": true, "oplCliAvailable": true},
          "pairedDevices": 0,
          "devices": [],
          "harnesses": [],
          "service": {"installed": false, "active": false},
          "desktop": {"available": true, "deviceId": "113359853", "serverHost": "desk.medopl.com", "configApplied": true, "tomlApplied": true, "passwordApplied": true, "autoConfigured": true}
        }
        """.data(using: .utf8)!
        let readyDecoded = try JSONDecoder().decode(HostStatusSnapshot.self, from: readyDesktopJson)
        XCTAssertEqual(readyDecoded.desktop?.passwordApplied, true)
    }
}
#endif
