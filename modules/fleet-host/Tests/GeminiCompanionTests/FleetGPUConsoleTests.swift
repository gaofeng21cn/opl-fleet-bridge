import AppKit
import SwiftUI
import XCTest
@testable import BridgePanels

final class FleetGPUConsoleTests: XCTestCase {
    @MainActor
    func testSixStateCompletenessCoversAllRequiredStates() {
        let fixedNow = Date(timeIntervalSince1970: 1_798_500_000)
        let showcase = FleetGPUConsoleSampleData.makeShowcaseSnapshot(now: fixedNow)
        let store = FleetGPUConsoleStore(
            fixtureSnapshot: showcase.snapshot,
            capabilities: showcase.capabilities,
            models: showcase.models,
            runtimeBaseline: showcase.runtimeBaseline,
            runs: showcase.runs,
            logs: showcase.logs
        )

        // 1. Online
        let primary = showcase.snapshot.nodes.first { $0.nodeId == "cuda-ws-primary" }!
        if case .online(let summary) = store.sixState(for: primary, now: fixedNow) {
            XCTAssertTrue(summary.contains("image-batch-storyboard-04"))
        } else {
            XCTFail("Expected .online state for active primary CUDA node")
        }

        // 2. S4 Sleeping with expected wake duration hint
        let sleeping = showcase.snapshot.nodes.first { $0.nodeId == "cuda-node-secondary" }!
        let sleepingState = store.sixState(for: sleeping, now: fixedNow)
        if case .sleeping(let wakeHint) = sleepingState {
            XCTAssertTrue(wakeHint.contains("35"))
            XCTAssertTrue(sleepingState.headline.contains("S4"))
        } else {
            XCTFail("Expected .sleeping state for S4 node")
        }

        // 3. Offline Unreachable
        var offlineNode = sleeping
        offlineNode.powerState = .offline
        offlineNode.wakeable = false
        if case .offline(let reason) = store.sixState(for: offlineNode, now: fixedNow) {
            XCTAssertFalse(reason.isEmpty)
        } else {
            XCTFail("Expected .offline state")
        }

        // 4. Stale Snapshot with explicit last_observed_at
        let staleFuture = fixedNow.addingTimeInterval(300)
        let staleState = store.sixState(for: primary, now: staleFuture)
        if case .unconfiguredOrStale(let observedAt) = staleState {
            XCTAssertEqual(observedAt, showcase.snapshot.observedAt)
            XCTAssertTrue(staleState.detailText.contains(showcase.snapshot.observedAt))
        } else {
            XCTFail("Expected .unconfiguredOrStale when snapshot age exceeds freshness window")
        }

        // 5. Async In-Progress
        let busyStore = FleetGPUConsoleStore(
            fixtureSnapshot: showcase.snapshot,
            inFlightActions: ["evict:cuda-ws-primary"]
        )
        if case .asyncInProgress(let opTitle) = busyStore.sixState(for: primary, now: fixedNow) {
            XCTAssertTrue(opTitle.contains("卸载"))
        } else {
            XCTFail("Expected .asyncInProgress when node action is in flight")
        }

        // 6. Recoverable Error (human reason + actionable suggestion)
        let errStore = FleetGPUConsoleStore(
            fixtureSnapshot: showcase.snapshot,
            recoverableError: (reason: "局域网探针连接超时", suggestion: "请检查工作站电源后按 ⌘R 重试")
        )
        if case .recoverableError(let reason, let suggestion) = errStore.sixState(for: primary, now: fixedNow) {
            XCTAssertEqual(reason, "局域网探针连接超时")
            XCTAssertTrue(suggestion.contains("⌘R"))
        } else {
            XCTFail("Expected .recoverableError when recoverableError is present")
        }
    }

    func testSegmentedVRAMAttributionAndPoliteEvictRedlineGuards() {
        let fixedNow = Date(timeIntervalSince1970: 1_798_500_000)
        let showcase = FleetGPUConsoleSampleData.makeShowcaseSnapshot(now: fixedNow)
        let primary = showcase.snapshot.nodes.first { $0.nodeId == "cuda-ws-primary" }!

        let segments = primary.vramSegments
        let mibSum = segments.reduce(0) { $0 + $1.mib }
        let fractionSum = segments.reduce(0.0) { $0 + $1.fraction }
        XCTAssertEqual(mibSum, primary.effectiveVRAMTotalMiB)
        XCTAssertEqual(fractionSum, 1.0, accuracy: 0.0001)
        XCTAssertTrue(segments.contains { $0.category == .comfy && $0.mib == 10_640 })
        XCTAssertTrue(segments.contains { $0.category == .tts && $0.mib == 5_480 })
        XCTAssertTrue(segments.contains { $0.category == .immichML && $0.mib == 320 })
        XCTAssertTrue(segments.contains { $0.category == .free && $0.mib == 6_744 })

        // ComfyUI is busy + leased -> MUST forbid polite eviction with human tooltip
        let comfy = primary.services.first { $0.serviceId == "comfy" }!
        let comfyElig = comfy.politeEvictEligibility(activeLeases: primary.activeLeases, nodePower: primary.powerState)
        XCTAssertFalse(comfyElig.canEvict)
        XCTAssertTrue(comfyElig.reasonTooltip.contains("推理"))

        // TTS is warm_idle & unleased -> MUST allow polite eviction
        let tts = primary.services.first { $0.serviceId == "tts" }!
        let ttsElig = tts.politeEvictEligibility(activeLeases: primary.activeLeases, nodePower: primary.powerState)
        XCTAssertTrue(ttsElig.canEvict)

        // Immich ML uses observe_and_avoid -> MUST disable external eviction
        let immich = primary.services.first { $0.serviceId == "immich-ml" }!
        let immichElig = immich.politeEvictEligibility(activeLeases: primary.activeLeases, nodePower: primary.powerState)
        XCTAssertFalse(immichElig.canEvict)
        XCTAssertTrue(immichElig.reasonTooltip.contains("observe_and_avoid"))

        // Node-level evictableWarmServices only includes warm-idle TTS, never busy ComfyUI
        XCTAssertEqual(primary.evictableWarmServices.map(\.serviceId), ["tts"])
    }

    @MainActor
    func testKeyboardShortcutsAndWindowLifecyclePauseTimersWithoutLeaking() {
        _ = NSApplication.shared
        // Live-mode store tests timer start/pause lifecycle without running external commands when hidden
        let liveStore = FleetGPUConsoleStore()
        XCTAssertFalse(liveStore.isPollingActive)
        liveStore.setPopoverFleetVisibility(true)
        XCTAssertTrue(liveStore.isPollingActive)
        liveStore.setPopoverFleetVisibility(false)
        XCTAssertFalse(liveStore.isPollingActive, "Timer must pause immediately when popover closes")

        let showcase = FleetGPUConsoleSampleData.makeShowcaseSnapshot()
        let fixtureStore = FleetGPUConsoleStore(
            fixtureSnapshot: showcase.snapshot,
            capabilities: showcase.capabilities,
            models: showcase.models,
            runtimeBaseline: showcase.runtimeBaseline,
            runs: showcase.runs,
            logs: showcase.logs
        )
        let controller = FleetConsoleWindowController(store: fixtureStore)

        XCTAssertTrue(controller.handleKeyEquivalent(characters: "2", modifierFlags: .command))
        XCTAssertEqual(fixtureStore.selectedTab, .services)

        XCTAssertTrue(controller.handleKeyEquivalent(characters: "3", modifierFlags: .command))
        XCTAssertEqual(fixtureStore.selectedTab, .models)

        XCTAssertTrue(controller.handleKeyEquivalent(characters: "4", modifierFlags: .command))
        XCTAssertEqual(fixtureStore.selectedTab, .activity)

        XCTAssertTrue(controller.handleKeyEquivalent(characters: "1", modifierFlags: .command))
        XCTAssertEqual(fixtureStore.selectedTab, .nodes)

        let tokenBefore = fixtureStore.searchFocusToken
        XCTAssertTrue(controller.handleKeyEquivalent(characters: "f", modifierFlags: .command))
        XCTAssertEqual(fixtureStore.searchFocusToken, tokenBefore + 1)

        XCTAssertTrue(controller.handleKeyEquivalent(characters: "r", modifierFlags: .command))

        // Show background without stealing focus (`activateApp: false`), then hide via ⌘W
        controller.show(tab: .services, activateApp: false)
        XCTAssertEqual(fixtureStore.selectedTab, .services)
        XCTAssertTrue(controller.handleKeyEquivalent(characters: "w", modifierFlags: .command))
        XCTAssertFalse(controller.isWindowOpen)
        controller.closeIfOpen()
    }

    func testHPCBurstTierConfigurationDetectionUsesRegistryOrEnv() throws {
        let tmpDir = FileManager.default.temporaryDirectory
            .appendingPathComponent("opl-fleet-hpc-tier-test-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: tmpDir, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: tmpDir) }

        XCTAssertFalse(FleetGPUConsoleStore.isHPCBurstTierConfigured(env: [:], registryDir: tmpDir))

        let fleetJSON = """
        {
          "burst_tiers": {
            "hpc": {
              "status_url": "https://hpc.example.test/agent/status.json",
              "ssh_host": "hpc-edge"
            }
          }
        }
        """
        try fleetJSON.data(using: .utf8)!.write(to: tmpDir.appendingPathComponent("fleet.json"))
        XCTAssertTrue(FleetGPUConsoleStore.isHPCBurstTierConfigured(env: [:], registryDir: tmpDir))

        let emptyDir = tmpDir.appendingPathComponent("empty", isDirectory: true)
        try FileManager.default.createDirectory(at: emptyDir, withIntermediateDirectories: true)
        XCTAssertTrue(
            FleetGPUConsoleStore.isHPCBurstTierConfigured(
                env: [
                    "OPL_HPC_STATUS_URL": "https://hpc.example.test/agent/status.json",
                    "OPL_HPC_SSH_HOST": "hpc-edge",
                ],
                registryDir: emptyDir
            )
        )
    }

    func testZeroPrivateHostnamesIPsOrUserPathsInConsoleSourcesAndFixtures() throws {
        let testFileURL = URL(fileURLWithPath: #filePath)
        let repoRoot = testFileURL
            .deletingLastPathComponent()
            .deletingLastPathComponent()
            .deletingLastPathComponent()
            .deletingLastPathComponent()
            .deletingLastPathComponent()

        let kitDir = repoRoot.appendingPathComponent("macos/OPLFleetBridgeKit")
        let filesToAudit = [
            "FleetGPUConsoleModels.swift",
            "FleetGPUConsoleStore.swift",
            "FleetConsoleWindowController.swift",
            "FleetConsoleViews.swift",
        ]

        let forbiddenSubstrings = [
            ["gao", "feng"].joined(),
            ["/", "Users", "/"].joined(),
            ["192", "168", ""].joined(separator: "."),
            ["100", "64", ""].joined(separator: "."),
            ["100", "100", ""].joined(separator: "."),
            ["fenggao", "lab"].joined(),
        ]

        for filename in filesToAudit {
            let content = try String(contentsOf: kitDir.appendingPathComponent(filename), encoding: .utf8)
            let lowered = content.lowercased()
            for token in forbiddenSubstrings {
                XCTAssertFalse(
                    lowered.contains(token.lowercased()),
                    "Privacy redline violation: found '\(token)' inside \(filename)"
                )
            }
        }

        let showcase = FleetGPUConsoleSampleData.makeShowcaseSnapshot()
        let encoded = try String(data: JSONEncoder().encode(showcase.snapshot), encoding: .utf8) ?? ""
        for token in forbiddenSubstrings {
            XCTAssertFalse(
                encoded.lowercased().contains(token.lowercased()),
                "Privacy redline violation in showcase fixture JSON: '\(token)'"
            )
        }
    }

    @MainActor
    func testOffscreenRenderAllFourConsoleTabsLightAndDarkWithoutStealingFocus() throws {
        _ = NSApplication.shared
        let liveNow = Date()
        let showcase = FleetGPUConsoleSampleData.makeShowcaseSnapshot(now: liveNow)

        let exportDirPath = ProcessInfo.processInfo.environment["OPL_EXPORT_CONSOLE_RENDERS_DIR"]
        if let exportDirPath, !exportDirPath.isEmpty {
            try FileManager.default.createDirectory(
                at: URL(fileURLWithPath: exportDirPath),
                withIntermediateDirectories: true
            )
        }

        let renderSize = NSSize(width: 1440, height: 900)
        let appearances: [(label: String, name: NSAppearance.Name, scheme: ColorScheme)] = [
            ("light", .aqua, .light),
            ("dark", .darkAqua, .dark),
        ]

        for tab in FleetGPUConsoleTab.allCases {
            for mode in appearances {
                let store = FleetGPUConsoleStore(
                    fixtureSnapshot: showcase.snapshot,
                    capabilities: showcase.capabilities,
                    models: showcase.models,
                    runtimeBaseline: showcase.runtimeBaseline,
                    runs: showcase.runs,
                    logs: showcase.logs,
                    initialTab: tab
                )
                if tab == .models {
                    store.isLogDrawerExpanded = true
                }

                let rootView = FleetConsoleRootView(store: store, onCloseToMenuBar: {})
                    .environment(\.colorScheme, mode.scheme)
                    .frame(width: renderSize.width, height: renderSize.height)

                let hosting = NSHostingView(rootView: rootView)
                hosting.frame = NSRect(origin: .zero, size: renderSize)
                hosting.appearance = NSAppearance(named: mode.name)

                let offscreenWindow = NSWindow(
                    contentRect: NSRect(x: -16_000, y: -16_000, width: renderSize.width, height: renderSize.height),
                    styleMask: [.titled, .closable, .miniaturizable, .resizable, .fullSizeContentView],
                    backing: .buffered,
                    defer: false
                )
                offscreenWindow.appearance = NSAppearance(named: mode.name)
                offscreenWindow.isReleasedWhenClosed = false
                offscreenWindow.contentView = hosting

                // Allow NavigationSplitView / NSSplitViewController hierarchy to settle offscreen without ordering front
                hosting.layoutSubtreeIfNeeded()
                RunLoop.main.run(until: Date().addingTimeInterval(0.06))
                hosting.layoutSubtreeIfNeeded()

                let rep = try XCTUnwrap(
                    hosting.bitmapImageRepForCachingDisplay(in: hosting.bounds),
                    "Failed to create bitmapImageRep for \(tab.rawValue)-\(mode.label)"
                )
                hosting.cacheDisplay(in: hosting.bounds, to: rep)

                XCTAssertGreaterThanOrEqual(rep.pixelsWide, Int(renderSize.width))
                XCTAssertGreaterThanOrEqual(rep.pixelsHigh, Int(renderSize.height))

                let pngData = try XCTUnwrap(
                    rep.representation(using: .png, properties: [:]),
                    "Failed to encode PNG for \(tab.rawValue)-\(mode.label)"
                )
                // Non-blank structural complexity check (a blank 1440x900 solid canvas compresses to < 8 KB)
                XCTAssertGreaterThan(
                    pngData.count,
                    25_000,
                    "Rendered PNG for \(tab.rawValue)-\(mode.label) looks unexpectedly blank (\(pngData.count) bytes)"
                )

                if let exportDirPath, !exportDirPath.isEmpty {
                    let filename = "console-\(tab.shortcutKey)-\(tab.rawValue)-\(mode.label).png"
                    let outURL = URL(fileURLWithPath: exportDirPath).appendingPathComponent(filename)
                    try pngData.write(to: outURL, options: .atomic)
                }

                offscreenWindow.contentView = nil
                offscreenWindow.close()
            }
        }
    }
}
