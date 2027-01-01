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
    func testDynamicBalanceZoneAndCooperativeAutoYieldDecodingAndSummaries() throws {
        let fixedNow = Date(timeIntervalSince1970: 1_798_500_000)
        let iso = ISO8601DateFormatter()
        iso.formatOptions = [.withInternetDateTime]
        let expStr = iso.string(from: fixedNow.addingTimeInterval(38))

        let rawJSON = """
        {
          "schema": "opl_fleet_gpu_status.v1",
          "controller": "ctrl-local",
          "observed_at": "\(iso.string(from: fixedNow))",
          "snapshot_source": "live_probe",
          "snapshot_age_ms": 12,
          "nodes": [
            {
              "node_id": "cuda-ws-primary",
              "logical_node_id": "ws-cuda-a",
              "display_name": "CUDA Workstation A",
              "tier": "lan",
              "gpu_api": "cuda",
              "power_state": "online",
              "vram_used_mib": 6144,
              "vram_total_mib": 24564
            },
            {
              "node_id": "cuda-node-secondary",
              "logical_node_id": "ws-cuda-b",
              "display_name": "CUDA Compact Node B",
              "tier": "lan",
              "gpu_api": "cuda",
              "power_state": "online",
              "vram_used_mib": 5820,
              "vram_total_mib": 24576
            }
          ],
          "waiting_demand": [
            {
              "ticket_id": "wait-1",
              "capability": "image.anime_nsfw",
              "service_id": "comfy",
              "priority": 850,
              "owner_task": "storyboard-01",
              "requested_node": "auto",
              "expires_at": "\(expStr)"
            }
          ],
          "balance_zone": {
            "active": true,
            "reserved_lanes": 1,
            "online_gpu_count": 2,
            "free_online_gpu_count": 0,
            "waiting_services": ["comfy"],
            "waiting_capabilities": ["image.anime_nsfw"],
            "yield_mode": "scale_down_to_one",
            "target_max_cards": 1,
            "yield_nodes": ["cuda-node-secondary"],
            "directives": {
              "tts": {
                "service_id": "tts",
                "held_cards": 2,
                "target_max_cards": 1,
                "yield_nodes": ["cuda-node-secondary"],
                "retain_nodes": ["cuda-ws-primary"],
                "yield_mode": "scale_down_to_one",
                "waiting_services": ["comfy"],
                "waiting_capabilities": ["image.anime_nsfw"]
              }
            }
          }
        }
        """

        let decoded = try JSONDecoder().decode(FleetGPUSnapshotDocument.self, from: Data(rawJSON.utf8))
        XCTAssertEqual(decoded.waitingDemand.count, 1)
        XCTAssertEqual(decoded.balanceZone?.yieldMode, "scale_down_to_one")
        XCTAssertEqual(decoded.balanceZone?.targetMaxCards, 1)

        let store = FleetGPUConsoleStore(fixtureSnapshot: decoded)
        let banner = try XCTUnwrap(store.dynamicYieldBannerSummary(now: fixedNow))
        XCTAssertEqual(banner.headline, "动态避让中 · tts 正在从 2 卡缩容至 1 卡礼让 image.anime_nsfw")
        XCTAssertEqual(banner.modeBadge, "多卡缩容 2→1")
        XCTAssertEqual(banner.reservedLanes, 1)
        XCTAssertEqual(banner.yieldNodeTitles, ["CUDA Compact Node B"])
        XCTAssertNotNil(store.yieldDirective(forNodeId: "cuda-node-secondary"))
        XCTAssertNil(store.yieldDirective(forNodeId: "cuda-ws-primary"))

        // Verify single_card_turn_yield mode headline
        var turnSnap = decoded
        turnSnap.balanceZone?.directives["tts"] = FleetGPUYieldDirective(
            serviceId: "tts",
            heldCards: 1,
            targetMaxCards: 0,
            yieldNodes: ["cuda-ws-primary"],
            retainNodes: [],
            yieldMode: "single_card_turn_yield",
            waitingServices: ["comfy"],
            waitingCapabilities: ["image.realistic_nsfw"]
        )
        let turnStore = FleetGPUConsoleStore(fixtureSnapshot: turnSnap)
        let turnBanner = try XCTUnwrap(turnStore.dynamicYieldBannerSummary(now: fixedNow))
        XCTAssertTrue(turnBanner.headline.contains("礼让 1 回合予 image.realistic_nsfw"))
        XCTAssertEqual(turnBanner.modeBadge, "单卡切片礼让 1 回合")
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

    @MainActor
    func testPhase5NativeTier0DesktopOccupancyAnd1800sModelSyncTimeout() throws {
        XCTAssertEqual(FleetGPUConsoleStore.modelSyncApplyTimeoutSeconds, 1800.0)

        let rawJSON = """
        {
          "schema": "opl_fleet_gpu_status.v1",
          "controller": "ctrl-apple-silicon",
          "observed_at": "2026-12-30T12:00:00Z",
          "nodes": [
            {
              "node_id": "ctrl-apple-silicon",
              "logical_node_id": "ctrl-apple-silicon",
              "display_name": "Studio M-Pro Controller",
              "tier": "local",
              "gpu_api": "mps",
              "scheduling_eligible_cuda": false,
              "priority": 400,
              "host": "loopback",
              "wakeable": false,
              "power_state": "online",
              "vram_used_mib": 0,
              "vram_total_mib": 0,
              "vram_free_mib": 0,
              "active_leases": [],
              "services": [
                {"id": "tts", "port": 18940, "kind": "tts", "endpoint": "", "online": true, "state": "warm_idle", "busy": false, "vram_used_mib": 0}
              ]
            },
            {
              "node_id": "cuda-livingroom-host",
              "logical_node_id": "cuda-livingroom",
              "display_name": "Living-Room 24G Host",
              "tier": "lan",
              "gpu_api": "cuda",
              "gpu_name": "NVIDIA GeForce RTX 3090",
              "scheduling_eligible_cuda": true,
              "desktop_occupied": true,
              "desktop_occupied_reason": "unregistered_vram_busy",
              "priority": 550,
              "host": "cuda-livingroom.example.invalid",
              "wakeable": true,
              "power_state": "online",
              "vram_used_mib": 14336,
              "vram_total_mib": 24576,
              "vram_free_mib": 10240,
              "temp_c": 61,
              "active_leases": [],
              "services": [
                {"id": "tts", "port": 18940, "kind": "tts", "endpoint": "", "online": true, "state": "warm_idle", "busy": false, "vram_used_mib": 4096}
              ]
            }
          ]
        }
        """.data(using: .utf8)!

        let decoded = try JSONDecoder().decode(FleetGPUSnapshotDocument.self, from: rawJSON)
        let enriched = FleetGPUConsoleStore.enrichSnapshotWithTiers(raw: decoded, hostPayload: nil)
        let tier0Nodes = enriched.nodes.filter { $0.tier == .tier0Local }
        XCTAssertEqual(tier0Nodes.count, 1, "Native tier=local node must be enriched in place without duplication")
        XCTAssertEqual(tier0Nodes[0].gpuApi, "mps")
        XCTAssertFalse(tier0Nodes[0].schedulingEligibleCuda)
        XCTAssertEqual(tier0Nodes[0].services.count, 1)
        XCTAssertGreaterThan(tier0Nodes[0].vramTotalMiB, 0)

        let occupiedNode = try XCTUnwrap(enriched.nodes.first { $0.nodeId == "cuda-livingroom-host" })
        XCTAssertTrue(occupiedNode.desktopOccupied)
        XCTAssertEqual(occupiedNode.desktopOccupiedReason, "unregistered_vram_busy")
        XCTAssertTrue(occupiedNode.evictableWarmServices.isEmpty, "Desktop-occupied host must block warm-service eviction")
        XCTAssertTrue(occupiedNode.primaryHolderSummary.contains("桌面/游戏占用避让中"))

        // Zero-focus-stealing offscreen Retina Light & Dark render check for the desktop_occupied capsule
        _ = NSApplication.shared
        let renderSize = NSSize(width: 1440, height: 900)
        let exportDirPath = ProcessInfo.processInfo.environment["OPL_EXPORT_CONSOLE_RENDERS_DIR"]
        if let exportDirPath, !exportDirPath.isEmpty {
            try FileManager.default.createDirectory(
                at: URL(fileURLWithPath: exportDirPath),
                withIntermediateDirectories: true
            )
        }
        for mode in [("light", NSAppearance.Name.aqua, ColorScheme.light), ("dark", NSAppearance.Name.darkAqua, ColorScheme.dark)] {
            let store = FleetGPUConsoleStore(fixtureSnapshot: enriched, initialTab: .nodes)
            store.selectedNodeId = "cuda-livingroom-host"
            let rootView = FleetConsoleRootView(store: store, onCloseToMenuBar: {})
                .environment(\.colorScheme, mode.2)
                .frame(width: renderSize.width, height: renderSize.height)
            let hosting = NSHostingView(rootView: rootView)
            hosting.frame = NSRect(origin: .zero, size: renderSize)
            hosting.appearance = NSAppearance(named: mode.1)
            let offscreenWindow = NSWindow(
                contentRect: NSRect(x: -16_000, y: -16_000, width: renderSize.width, height: renderSize.height),
                styleMask: [.titled, .closable, .resizable, .fullSizeContentView],
                backing: .buffered,
                defer: false
            )
            offscreenWindow.appearance = NSAppearance(named: mode.1)
            offscreenWindow.isReleasedWhenClosed = false
            offscreenWindow.contentView = hosting
            hosting.layoutSubtreeIfNeeded()
            RunLoop.main.run(until: Date().addingTimeInterval(0.05))
            hosting.layoutSubtreeIfNeeded()
            let rep = try XCTUnwrap(hosting.bitmapImageRepForCachingDisplay(in: hosting.bounds))
            hosting.cacheDisplay(in: hosting.bounds, to: rep)
            let pngData = try XCTUnwrap(rep.representation(using: .png, properties: [:]))
            XCTAssertGreaterThan(pngData.count, 25_000)
            if let exportDirPath, !exportDirPath.isEmpty {
                let outURL = URL(fileURLWithPath: exportDirPath).appendingPathComponent("console-p5-occupied-\(mode.0).png")
                try pngData.write(to: outURL, options: .atomic)
            }
            offscreenWindow.contentView = nil
            offscreenWindow.close()
        }
    }

    private final class StubGatewayURLProtocol: URLProtocol, @unchecked Sendable {
        static var handler: ((URLRequest) throws -> (HTTPURLResponse, Data))?

        override class func canInit(with request: URLRequest) -> Bool { true }
        override class func canonicalRequest(for request: URLRequest) -> URLRequest { request }

        override func startLoading() {
            guard let handler = Self.handler else {
                client?.urlProtocol(self, didFailWithError: URLError(.badServerResponse))
                return
            }
            do {
                let (response, data) = try handler(request)
                client?.urlProtocol(self, didReceive: response, cacheStoragePolicy: .notAllowed)
                client?.urlProtocol(self, didLoad: data)
                client?.urlProtocolDidFinishLoading(self)
            } catch {
                client?.urlProtocol(self, didFailWithError: error)
            }
        }

        override func stopLoading() {}
    }

    func testGatewayV31StatusDecodingURLResolutionAndLoopbackClient() async throws {
        // 1. Decode :18945 /v1/status payload using `gpu_nodes` key
        let gatewayJSON = """
        {
          "ok": true,
          "engine": "opl-fleet-gateway",
          "version": "3.1.0",
          "controller": "ctrl-host",
          "observed_at": "2027-01-01T10:00:00Z",
          "waiting_demand": [
            {
              "ticket_id": "t-gw-1",
              "capability": "tts.zh",
              "service_id": "tts",
              "priority": 850,
              "expires_at": "2027-01-01T10:01:00Z"
            }
          ],
          "balance_zone": {
            "active": true,
            "reserved_lanes": 1,
            "online_gpu_count": 2,
            "free_online_gpu_count": 0,
            "waiting_services": ["tts"],
            "waiting_capabilities": ["tts.zh"],
            "directives": {}
          },
          "gpu_nodes": [
            {
              "node_id": "cuda-primary-host",
              "logical_node_id": "cuda-primary",
              "display_name": "Primary CUDA Host",
              "tier": "lan",
              "gpu_api": "cuda",
              "gpu_name": "NVIDIA RTX GPU",
              "scheduling_eligible_cuda": true,
              "priority": 850,
              "host": "cuda-primary.example.invalid",
              "wakeable": true,
              "power_state": "online",
              "vram_used_mib": 12288,
              "vram_total_mib": 24576,
              "vram_free_mib": 12288,
              "temp_c": 52,
              "active_leases": [
                {
                  "lease_id": "lease-gw-1",
                  "generation": 42,
                  "nonce": "nonce-demo-1",
                  "owner_task": "cap-tts-zh-demo",
                  "workload_class": "foreground",
                  "priority": 850,
                  "expires_at": "2027-01-01T10:05:00Z",
                  "exclusive_node": false,
                  "service_id": "tts",
                  "capability": "tts.zh"
                }
              ],
              "services": [
                {"id": "tts", "port": 18940, "kind": "tts", "endpoint": "", "online": true, "state": "busy", "busy": true, "vram_used_mib": 10240}
              ]
            }
          ]
        }
        """.data(using: .utf8)!

        let decodedDirect = try JSONDecoder().decode(FleetGPUSnapshotDocument.self, from: gatewayJSON)
        XCTAssertEqual(decodedDirect.snapshotSource, "gateway")
        XCTAssertEqual(decodedDirect.nodes.count, 1)
        XCTAssertEqual(decodedDirect.nodes[0].nodeId, "cuda-primary-host")
        XCTAssertEqual(decodedDirect.nodes[0].activeLeases.count, 1)
        XCTAssertEqual(decodedDirect.waitingDemand.count, 1)
        XCTAssertEqual(decodedDirect.balanceZone?.active, true)

        // 2. URL resolution precedence: env > node.toml > default loopback
        let tmpHome = FileManager.default.temporaryDirectory
            .appendingPathComponent("opl-gw-test-\(UUID().uuidString)", isDirectory: true)
        let cfgDir = tmpHome.appendingPathComponent(".config/opl", isDirectory: true)
        try FileManager.default.createDirectory(at: cfgDir, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: tmpHome) }

        XCTAssertEqual(
            FleetGPUConsoleStore.resolveFleetGatewayURL(environment: [:], homeDirectory: tmpHome).absoluteString,
            "http://127.0.0.1:18945"
        )
        try "fleet_gateway_url = \"http://127.0.0.1:19945/\"\n".write(
            to: cfgDir.appendingPathComponent("node.toml"),
            atomically: true,
            encoding: .utf8
        )
        XCTAssertEqual(
            FleetGPUConsoleStore.resolveFleetGatewayURL(environment: [:], homeDirectory: tmpHome).absoluteString,
            "http://127.0.0.1:19945"
        )
        XCTAssertEqual(
            FleetGPUConsoleStore.resolveFleetGatewayURL(
                environment: ["OPL_FLEET_GATEWAY_URL": "http://127.0.0.1:20945/"],
                homeDirectory: tmpHome
            ).absoluteString,
            "http://127.0.0.1:20945"
        )

        // 3. Stubbed URLSession tests for GET /v1/status and POST /v1/leases/release
        let config = URLSessionConfiguration.ephemeral
        config.protocolClasses = [StubGatewayURLProtocol.self]
        let stubSession = URLSession(configuration: config)
        defer { stubSession.invalidateAndCancel() }
        let testGW = URL(string: "http://127.0.0.1:18945")!

        StubGatewayURLProtocol.handler = { req in
            XCTAssertEqual(req.httpMethod, "GET")
            XCTAssertEqual(req.url?.path, "/v1/status")
            let resp = HTTPURLResponse(url: req.url!, statusCode: 200, httpVersion: "HTTP/1.1", headerFields: nil)!
            return (resp, gatewayJSON)
        }
        let fetched = await FleetGPUConsoleStore.fetchGatewayStatus(gatewayURL: testGW, session: stubSession)
        XCTAssertEqual(fetched?.snapshotSource, "gateway")
        XCTAssertEqual(fetched?.nodes.count, 1)

        let lease = FleetGPUActiveLease(
            leaseId: "lease-gw-1",
            nodeId: "cuda-primary-host",
            generation: 42,
            nonce: "nonce-demo-1",
            ownerTask: "cap-tts-zh-demo",
            workloadClass: "foreground",
            priority: 850,
            expiresAt: "2027-01-01T10:05:00Z",
            ttlRemainingSeconds: 300,
            exclusiveNode: false
        )

        // 200 ok
        StubGatewayURLProtocol.handler = { req in
            XCTAssertEqual(req.httpMethod, "POST")
            XCTAssertEqual(req.url?.path, "/v1/leases/release")
            let body = "{\"ok\":true,\"released\":true}".data(using: .utf8)!
            let resp = HTTPURLResponse(url: req.url!, statusCode: 200, httpVersion: "HTTP/1.1", headerFields: nil)!
            return (resp, body)
        }
        let okRes = await FleetGPUConsoleStore.releaseLeaseViaGateway(
            nodeId: "cuda-primary-host", lease: lease, gatewayURL: testGW, session: stubSession
        )
        XCTAssertTrue(okRes.handled)
        XCTAssertTrue(okRes.succeeded)
        XCTAssertEqual(okRes.statusCode, 200)

        // 409 CAS rejection -> handled=true, succeeded=false (no fallback retry)
        StubGatewayURLProtocol.handler = { req in
            let body = "{\"ok\":false,\"error_code\":\"cas_mismatch\",\"message\":\"nonce mismatch\"}".data(using: .utf8)!
            let resp = HTTPURLResponse(url: req.url!, statusCode: 409, httpVersion: "HTTP/1.1", headerFields: nil)!
            return (resp, body)
        }
        let conflictRes = await FleetGPUConsoleStore.releaseLeaseViaGateway(
            nodeId: "cuda-primary-host", lease: lease, gatewayURL: testGW, session: stubSession
        )
        XCTAssertTrue(conflictRes.handled)
        XCTAssertFalse(conflictRes.succeeded)
        XCTAssertEqual(conflictRes.statusCode, 409)
        XCTAssertEqual(conflictRes.detail, "nonce mismatch")

        // 503 unavailable -> handled=false (caller falls back to CLI)
        StubGatewayURLProtocol.handler = { req in
            let body = "{\"ok\":false,\"error_code\":\"lease_unavailable\"}".data(using: .utf8)!
            let resp = HTTPURLResponse(url: req.url!, statusCode: 503, httpVersion: "HTTP/1.1", headerFields: nil)!
            return (resp, body)
        }
        let unavailableRes = await FleetGPUConsoleStore.releaseLeaseViaGateway(
            nodeId: "cuda-primary-host", lease: lease, gatewayURL: testGW, session: stubSession
        )
        XCTAssertFalse(unavailableRes.handled)
        XCTAssertFalse(unavailableRes.succeeded)
        XCTAssertEqual(unavailableRes.statusCode, 503)
        StubGatewayURLProtocol.handler = nil
    }

    @MainActor
    func testRequestGenerationGuardRejectsOutOfOrderStaleSnapshot() {
        let store = FleetGPUConsoleStore(fixtureSnapshot: nil)
        let doc1 = FleetGPUSnapshotDocument(
            schema: "opl_fleet_gpu_status.v1",
            controller: "ctrl-1",
            observedAt: "2027-01-01T10:00:00Z",
            nodes: []
        )
        let doc2 = FleetGPUSnapshotDocument(
            schema: "opl_fleet_gpu_status.v1",
            controller: "ctrl-2",
            observedAt: "2027-01-01T10:00:05Z",
            nodes: []
        )

        let gen1 = store.nextSnapshotRequestGeneration()
        let gen2 = store.nextSnapshotRequestGeneration()
        XCTAssertLessThan(gen1, gen2)

        XCTAssertTrue(store.applySnapshotIfCurrent(generation: gen2, document: doc2))
        XCTAssertEqual(store.snapshot?.controller, "ctrl-2")

        // Late response from gen1 must NOT overwrite newer gen2 state
        XCTAssertFalse(store.applySnapshotIfCurrent(generation: gen1, document: doc1))
        XCTAssertEqual(store.snapshot?.controller, "ctrl-2")
    }

    func testResolveFleetGatewayURLUsesExactKeyAndLoopbackValidation() async throws {
        let tmpHome = FileManager.default.temporaryDirectory
            .appendingPathComponent("opl-gw-loopback-test-\(UUID().uuidString)", isDirectory: true)
        let cfgDir = tmpHome.appendingPathComponent(".config/opl", isDirectory: true)
        try FileManager.default.createDirectory(at: cfgDir, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: tmpHome) }

        // Accept valid localhost & IPv6 loopback URLs
        XCTAssertEqual(
            FleetGPUConsoleStore.resolveFleetGatewayURL(
                environment: ["OPL_FLEET_GATEWAY_URL": "http://localhost:19945/"],
                homeDirectory: tmpHome
            ).absoluteString,
            "http://localhost:19945"
        )
        XCTAssertEqual(
            FleetGPUConsoleStore.resolveFleetGatewayURL(
                environment: ["OPL_FLEET_GATEWAY_URL": "http://[::1]:19945/"],
                homeDirectory: tmpHome
            ).absoluteString,
            "http://[::1]:19945"
        )

        // Reject non-loopback or credential-bearing env URLs (fallback to default loopback)
        XCTAssertEqual(
            FleetGPUConsoleStore.resolveFleetGatewayURL(
                environment: ["OPL_FLEET_GATEWAY_URL": "http://evil.example.com:18945"],
                homeDirectory: tmpHome
            ).absoluteString,
            "http://127.0.0.1:18945"
        )
        XCTAssertEqual(
            FleetGPUConsoleStore.resolveFleetGatewayURL(
                environment: ["OPL_FLEET_GATEWAY_URL": "http://user:pass@127.0.0.1:19945"],
                homeDirectory: tmpHome
            ).absoluteString,
            "http://127.0.0.1:18945"
        )

        // Exact key matching: ignore `fleet_gateway_url_override` and reject non-loopback `fleet_gateway_url`
        try """
        fleet_gateway_url_override = "http://127.0.0.1:29999"
        fleet_gateway_url = "http://evil.example.com:28888"
        """.write(to: cfgDir.appendingPathComponent("node.toml"), atomically: true, encoding: .utf8)
        XCTAssertEqual(
            FleetGPUConsoleStore.resolveFleetGatewayURL(environment: [:], homeDirectory: tmpHome).absoluteString,
            "http://127.0.0.1:18945"
        )

        try """
        fleet_gateway_url_override = "http://127.0.0.1:29999"
        fleet_gateway_url = "http://[::1]:21945/"
        """.write(to: cfgDir.appendingPathComponent("node.toml"), atomically: true, encoding: .utf8)
        XCTAssertEqual(
            FleetGPUConsoleStore.resolveFleetGatewayURL(environment: [:], homeDirectory: tmpHome).absoluteString,
            "http://[::1]:21945"
        )

        // releaseLeaseViaGateway must refuse sending CAS nonce to non-loopback gatewayURL
        let lease = FleetGPUActiveLease(
            leaseId: "lease-nonloop",
            nodeId: "cuda-primary-host",
            generation: 1,
            nonce: "secret-cas-nonce",
            ownerTask: "cap-demo",
            workloadClass: "foreground",
            priority: 850,
            expiresAt: "2027-01-01T10:05:00Z",
            ttlRemainingSeconds: 300,
            exclusiveNode: false
        )
        let blocked = await FleetGPUConsoleStore.releaseLeaseViaGateway(
            nodeId: "cuda-primary-host",
            lease: lease,
            gatewayURL: URL(string: "http://attacker.example.com:18945")!
        )
        XCTAssertTrue(blocked.handled)
        XCTAssertFalse(blocked.succeeded)
        XCTAssertEqual(blocked.statusCode, 0)
        XCTAssertTrue(blocked.detail.contains("非回环"))
    }
}
