import AppKit
import OPLMacMenuBarKit
import SwiftUI
import XCTest
@testable import BridgePanels

final class BridgePopoverLayoutTests: XCTestCase {
    @MainActor
    func testOnlyViewportShrinksWhenHostCapsHeight() throws {
        _ = NSApplication.shared
        for (height, headerHeight) in [(817, 104), (600, 180), (853, 104)] {
            let root = BridgePopoverLayout(accentTint: .blue, heightLimit: CGFloat(height)) {
                Color.blue.frame(height: CGFloat(headerHeight))
            } content: {
                Color.green.frame(height: 1200)
            } footer: {
                Color.red.frame(height: 69)
            }
            let host = NSHostingView(rootView: root)
            XCTAssertEqual(host.fittingSize.height, CGFloat(height), accuracy: 0.5)
            let window = NSWindow(contentRect: NSRect(x: 0, y: 0, width: 408, height: height),
                                  styleMask: .borderless, backing: .buffered, defer: false)
            window.contentView = host
            host.layoutSubtreeIfNeeded()
            let scroll = try XCTUnwrap(scrollView(in: host))
            let frame = host.convert(scroll.bounds, from: scroll)
            XCTAssertEqual(frame.minY, CGFloat(host.isFlipped ? headerHeight : 69), accuracy: 0.5)
            XCTAssertEqual(frame.height, CGFloat(height - headerHeight - 69), accuracy: 0.5)
            XCTAssertEqual(try XCTUnwrap(scroll.documentView).frame.height, 1200, accuracy: 0.5)
        }
    }

    @MainActor
    func testUnifiedPopoverWithActionErrorBannerAndOnboardingFitsWithinHeightLimit() throws {
        _ = NSApplication.shared
        let nodes = (1...8).map { index in
            FleetBridgeNodeItem(
                nodeId: "node-\(index)",
                displayName: "Compute Node \(index)",
                site: "lab",
                networkTier: "lan",
                liveState: .readyLan,
                hardwareSummary: "macos · arm64"
            )
        }
        let dispatches = (1...6).map { index in
            FleetBridgeDispatchItem(
                runId: "run-\(index)",
                executedOn: "node-\(index)",
                commandSummary: "npm test",
                status: .completed,
                startedAt: "2026-12-20T08:00:00Z"
            )
        }
        let hostPayload = FleetHostSlotPayload(
            daemonAlive: true,
            fdaGranted: false,
            accessibilityGranted: false,
            geminiInstalled: false,
            nodes: nodes,
            recentDispatches: dispatches
        )
        let slots: [FleetBridgeSlotID: FleetBridgeSlotEnvelope] = [
            .host: FleetBridgeSlotEnvelope(slotId: .host, appName: "Host", host: hostPayload),
        ]
        var prefs = FleetBridgePreferences()
        prefs.enabledPlugins = [.fleetHost]
        prefs.onboardingDismissed = false
        let state = FleetBridgeElection.evaluate(selfSlot: .bridge, preferences: prefs, slots: slots)
        let updater = OPLAppUpdater(startImmediately: false, launchBackgroundCheckDelay: nil)
        let longError = Array(repeating: "stderr line with diagnostic details", count: 14).joined(separator: "\n")

        for limit in [CGFloat(736), CGFloat(600)] {
            var selectedTab: FleetBridgeTab = .fleet
            let popover = FleetBridgeUnifiedPopover(
                state: state,
                selectedTab: Binding(get: { selectedTab }, set: { selectedTab = $0 }),
                updater: updater,
                appName: "OPL Fleet Bridge",
                onSendAction: { _ in },
                onToggleCooperation: { _ in },
                onToggleNotifications: { _ in },
                onRefresh: {},
                onQuit: {},
                actionError: longError,
                onDismissActionError: {},
                maxPopoverHeight: limit
            ) {
                EmptyView()
            }
            let host = NSHostingView(rootView: popover)
            XCTAssertLessThanOrEqual(host.fittingSize.width, 408.5)
            XCTAssertLessThanOrEqual(host.fittingSize.height, limit + 0.5)

            let window = NSWindow(
                contentRect: NSRect(x: 0, y: 0, width: 408, height: limit),
                styleMask: .borderless,
                backing: .buffered,
                defer: false
            )
            window.contentView = host
            host.layoutSubtreeIfNeeded()
            let scroll = try XCTUnwrap(scrollView(in: host))
            let frame = host.convert(scroll.bounds, from: scroll)
            XCTAssertGreaterThan(frame.minY, 0, "Scroll viewport must leave room for header/footer inside popover")
            XCTAssertLessThan(frame.maxY, limit, "Scroll viewport must leave room for header/footer inside popover")
            XCTAssertGreaterThan(frame.height, 0)
        }
    }

    func testCompactBannerMessageNormalizesAndTruncatesLongErrors() {
        XCTAssertNil(FleetBridgeUnifiedPopover<EmptyView>.compactBannerMessage("   \n\t  "))
        XCTAssertEqual(
            FleetBridgeUnifiedPopover<EmptyView>.compactBannerMessage("line 1\n\n  line\t2  "),
            "line 1 line 2"
        )
        let raw = String(repeating: "a", count: 240)
        let compact = FleetBridgeUnifiedPopover<EmptyView>.compactBannerMessage(raw)
        XCTAssertEqual(compact?.count, 180)
        XCTAssertTrue(compact?.hasSuffix("…") == true)
    }

    @MainActor
    func testPopoverNeverOverflowsHorizontallyWithExclusiveGpuTagsAndQueuedJobs() throws {
        _ = NSApplication.shared
        let nodes: [FleetBridgeNodeItem] = [
            FleetBridgeNodeItem(
                nodeId: "gaofeng-mini-m5pro",
                displayName: "M5 Pro Mac mini",
                site: "home",
                networkTier: "lan",
                liveState: .readyLan,
                labels: ["macos", "apple-silicon", "controller", "tart"],
                cpuCores: 18,
                memoryGb: 64,
                isLocal: true,
                priority: 950
            ),
            FleetBridgeNodeItem(
                nodeId: "gaofeng-workstation",
                displayName: "RTX 4090 Workstation",
                site: "home",
                networkTier: "lan",
                liveState: .leased,
                labels: ["windows", "wsl2", "gpu", "cuda"],
                cpuCores: 32,
                memoryGb: 64,
                gpuSummary: "NVIDIA GeForce RTX 4090 24GB",
                activeLeaseOwner: "voxcpm2-batch",
                wakeCapable: true,
                sleepCapable: false,
                isLocal: false,
                priority: 900
            ),
            FleetBridgeNodeItem(
                nodeId: "gaofeng-nuc",
                displayName: "RTX 3090 NUC",
                site: "home",
                networkTier: "lan",
                liveState: .readyLan,
                labels: ["windows", "wsl2", "gpu", "cuda"],
                cpuCores: 24,
                memoryGb: 64,
                gpuSummary: "NVIDIA GeForce RTX 3090 24GB",
                wakeCapable: true,
                sleepCapable: true,
                isLocal: false,
                priority: 850
            ),
            FleetBridgeNodeItem(
                nodeId: "gaofeng-mbp-m4max",
                displayName: "M4 Max MacBook Pro",
                site: "portable",
                networkTier: "lan",
                liveState: .readyLan,
                labels: ["macos", "apple-silicon"],
                cpuCores: 16,
                memoryGb: 128,
                sleepCapable: true,
                isLocal: false,
                priority: 820
            ),
            FleetBridgeNodeItem(
                nodeId: "gaofeng-gpu-multi-lock",
                displayName: "Multi-Tag GPU Server",
                site: "lab",
                networkTier: "lan",
                liveState: .leased,
                labels: ["windows", "wsl2", "gpu", "cuda"],
                cpuCores: 64,
                memoryGb: 192,
                gpuSummary: "NVIDIA RTX 6000 Ada 48GB",
                activeLeaseOwner: "extremely-long-lease-owner-identifier-20261221",
                sleepCapable: true,
                isLocal: false,
                priority: 800
            ),
            FleetBridgeNodeItem(
                nodeId: "gaofeng-mba-m2",
                displayName: "M2 MacBook Air",
                site: "portable",
                networkTier: "tailscale",
                liveState: .sleepingWakeable,
                labels: ["macos", "apple-silicon"],
                cpuCores: 8,
                memoryGb: 24,
                wakeCapable: true,
                isLocal: false,
                priority: 600
            ),
        ]
        let slotStatuses: [String: FleetNodeSlotStatus] = [
            "gaofeng-mini-m5pro": FleetNodeSlotStatus(maxSlots: 4, usedSlots: 0, configuredExclusiveTags: ["tart"]),
            "gaofeng-workstation": FleetNodeSlotStatus(
                maxSlots: 6,
                usedSlots: 1,
                heldExclusiveTags: ["gpu-exclusive"],
                configuredExclusiveTags: ["gpu-exclusive"],
                activeLeaseCount: 1
            ),
            "gaofeng-nuc": FleetNodeSlotStatus(maxSlots: 5, usedSlots: 0, configuredExclusiveTags: ["gpu-exclusive"]),
            "gaofeng-mbp-m4max": FleetNodeSlotStatus(maxSlots: 6, usedSlots: 0),
            "gaofeng-gpu-multi-lock": FleetNodeSlotStatus(
                maxSlots: 8,
                usedSlots: 4,
                heldExclusiveTags: ["gpu-exclusive", "vram-48g-exclusive", "cuda-exclusive"],
                configuredExclusiveTags: ["gpu-exclusive", "vram-48g-exclusive", "cuda-exclusive"],
                activeLeaseCount: 2
            ),
        ]
        let queuedJobs: [FleetQueuedJobItem] = [
            FleetQueuedJobItem(
                queueId: "q_workstation_gpu_01",
                targetHost: "gaofeng-workstation",
                slots: 2,
                exclusiveNode: true,
                exclusiveTags: ["gpu-exclusive", "vram-24g-exclusive"],
                waitReason: "exclusive_tag_conflict:gpu-exclusive",
                summary: "python3 render_voiceover.py --batch all",
                originCarrier: "gemini",
                originContext: "opl-ops-content-matrix",
                position: 1
            ),
        ]
        let dispatches: [FleetBridgeDispatchItem] = [
            FleetBridgeDispatchItem(
                runId: "run-gpu-1",
                originCarrier: "gemini",
                originContext: "opl-ops-content-matrix",
                executedOn: "gaofeng-workstation",
                routeChannel: "tailscale_or_ssh",
                commandSummary: "python3 synth.py",
                status: .started,
                startedAt: "2026-12-21T00:40:00Z",
                woken: true,
                promotedJobId: "job_promoted_01"
            ),
        ]
        let hostPayload = FleetHostSlotPayload(
            daemonAlive: true,
            fdaGranted: true,
            accessibilityGranted: true,
            screenRecordingGranted: true,
            geminiInstalled: true,
            geminiMcpConfigured: true,
            geminiConnectorsEnabled: true,
            geminiSkillInstalled: true,
            geminiSandboxExecReady: true,
            localRunningJobs: 1,
            remoteRunningJobs: 2,
            remoteQueuedJobs: 1,
            nodes: nodes,
            nodeSlotStatuses: slotStatuses,
            queuedJobs: queuedJobs,
            recentDispatches: dispatches
        )
        let agentPayload = FleetAgentSlotPayload(
            tokensPerSecond: 25_700,
            inputTokensPerSecond: 18_000,
            cachedInputTokensPerSecond: 14_000,
            outputTokensPerSecond: 5_200,
            reasoningTokensPerSecond: 2_500,
            requestsPerMinute: 42.5,
            activeSessions: 3,
            cacheRatio: 0.78
        )
        let linkPayload = FleetLinkSlotPayload(
            remoteEnabled: true,
            relayStatus: "ready",
            computerName: "M5 Pro Mac mini",
            accountSignedIn: true,
            accountEmail: "gaofeng@medopl.com",
            connectedDevices: 2,
            pairedDevices: 3
        )
        let gatewayPayload = FleetGatewaySlotPayload(
            signedIn: true,
            accountEmail: "gaofeng@medopl.com",
            balanceAmount: 128.50
        )
        let slots: [FleetBridgeSlotID: FleetBridgeSlotEnvelope] = [
            .host: FleetBridgeSlotEnvelope(slotId: .host, appName: "Host", host: hostPayload),
            .agent: FleetBridgeSlotEnvelope(slotId: .agent, appName: "Agent", agent: agentPayload),
            .link: FleetBridgeSlotEnvelope(slotId: .link, appName: "Link", link: linkPayload),
            .gateway: FleetBridgeSlotEnvelope(slotId: .gateway, appName: "Gateway", gateway: gatewayPayload),
        ]
        var prefs = FleetBridgePreferences()
        prefs.enabledPlugins = Set(FleetBridgePluginID.allCases)
        prefs.onboardingDismissed = true
        let state = FleetBridgeElection.evaluate(selfSlot: .bridge, preferences: prefs, slots: slots)
        let updater = OPLAppUpdater(startImmediately: false, launchBackgroundCheckDelay: nil)

        for tab in [FleetBridgeTab.fleet, .fuel, .link] {
            var selectedTab = tab
            let popover = FleetBridgeUnifiedPopover(
                state: state,
                selectedTab: Binding(get: { selectedTab }, set: { selectedTab = $0 }),
                updater: updater,
                appName: "OPL Fleet Bridge",
                versionLabel: "OPL Fleet Bridge v1.2.7",
                onSendAction: { _ in },
                onToggleCooperation: { _ in },
                onToggleNotifications: { _ in },
                onRefresh: {},
                onQuit: {},
                onPluginsChanged: { _ in },
                maxPopoverHeight: 820
            ) {
                EmptyView()
            }
            let host = NSHostingView(rootView: popover)
            XCTAssertEqual(host.fittingSize.width, 408, accuracy: 0.5, "tab=\(tab)")
            let height = min(820, ceil(host.fittingSize.height))
            let window = NSWindow(
                contentRect: NSRect(x: 0, y: 0, width: 408, height: height),
                styleMask: .borderless,
                backing: .buffered,
                defer: false
            )
            window.appearance = NSAppearance(named: .aqua)
            window.contentView = host
            host.layoutSubtreeIfNeeded()

            let scroll = try XCTUnwrap(scrollView(in: host))
            let scrollFrame = host.convert(scroll.bounds, from: scroll)
            XCTAssertGreaterThanOrEqual(
                scrollFrame.minX,
                -0.5,
                "Scroll viewport overflowed left edge (\(scrollFrame.minX)) on tab \(tab)"
            )
            XCTAssertLessThanOrEqual(
                scrollFrame.maxX,
                408.5,
                "Scroll viewport overflowed right edge (\(scrollFrame.maxX)) on tab \(tab)"
            )
            let docView = try XCTUnwrap(scroll.documentView)
            XCTAssertLessThanOrEqual(
                docView.frame.width,
                408.5,
                "Scroll documentView width (\(docView.frame.width)) exceeded 408pt popover width on tab \(tab)"
            )
            assertSubviewsStayWithinHorizontalBounds(of: host, root: host, maxWidth: 408, context: "host-\(tab)")
            assertSubviewsStayWithinHorizontalBounds(of: docView, root: docView, maxWidth: 408, context: "doc-\(tab)")

            if tab == .fleet,
               let snapshotPath = ProcessInfo.processInfo.environment["OPL_EXPORT_POPOVER_SNAPSHOT"],
               !snapshotPath.isEmpty,
               let rep = host.bitmapImageRepForCachingDisplay(in: host.bounds)
            {
                host.cacheDisplay(in: host.bounds, to: rep)
                if let png = rep.representation(using: .png, properties: [:]) {
                    try png.write(to: URL(fileURLWithPath: snapshotPath), options: .atomic)
                }
            }
        }

        XCTAssertEqual(slotStatuses["gaofeng-workstation"]?.compactBadgeLabel, "1/6 槽 · 🔒gpu-exclusive")
        XCTAssertEqual(slotStatuses["gaofeng-workstation"]?.uiCompactBadgeLabel, "1/6 槽 · 🔒gpu")
        XCTAssertEqual(slotStatuses["gaofeng-gpu-multi-lock"]?.uiCompactBadgeLabel, "4/8 槽 · 🔒gpu,vram-48g+1")
        XCTAssertEqual(queuedJobs[0].uiCompactExclusiveTagsLabel, "🔒gpu,vram-24g")
    }

    @MainActor
    func testServicesTabWithWebUIQuickJumpFitsWithinPopoverWidthAndHeight() throws {
        _ = NSApplication.shared
        let plugins = [
            ServicePluginRuntimeStatus(
                id: "svc-photos",
                title: "Photo Search (:2283)",
                summary: "Read-only library",
                category: .infrastructure,
                symbol: "photo.stack.fill",
                driver: .launchd,
                enabled: true,
                state: .healthy,
                detail: "PID 100 · HTTP 200",
                webURL: "http://127.0.0.1:2283/",
                webLabel: "Photos Console"
            ),
            ServicePluginRuntimeStatus(
                id: "svc-gateway",
                title: "Gateway Console",
                summary: "Local gateway",
                category: .daemon,
                symbol: "network",
                driver: .launchd,
                enabled: true,
                state: .healthy,
                detail: "PID 101 · HTTP 200",
                webURL: "http://127.0.0.1:18789/",
                webLabel: "Gateway"
            ),
            ServicePluginRuntimeStatus(
                id: "svc-matrix",
                title: "Matrix Telemetry",
                summary: "Local state hub reporter",
                category: .telemetry,
                symbol: "waveform.path.ecg",
                driver: .process,
                enabled: true,
                state: .degraded,
                detail: "reconnecting",
                webURL: "http://127.0.0.1:18950/console",
                webLabel: "Matrix Console With Long Label"
            ),
            ServicePluginRuntimeStatus(
                id: "svc-cockpit",
                title: "Fleet Status Reporter",
                summary: "Cockpit dashboard",
                category: .telemetry,
                symbol: "antenna.radiowaves.left.and.right",
                driver: .process,
                enabled: false,
                state: .stopped,
                detail: "disabled",
                webURL: "http://127.0.0.1:8787/",
                webLabel: "Fleet Cockpit"
            ),
            ServicePluginRuntimeStatus(
                id: "svc-api",
                title: "API Worker (:3003)",
                summary: "No web UI",
                category: .infrastructure,
                symbol: "cpu.fill",
                driver: .launchd,
                enabled: true,
                state: .healthy,
                detail: "PID 102 · HTTP 200"
            ),
        ]
        let state = FleetBridgeElection.evaluate(
            selfSlot: .bridge,
            slots: [:],
            servicePlugins: plugins
        )
        let updater = OPLAppUpdater(startImmediately: false, launchBackgroundCheckDelay: nil)
        let limit: CGFloat = 680
        var selectedTab: FleetBridgeTab = .services
        let popover = FleetBridgeUnifiedPopover(
            state: state,
            selectedTab: Binding(get: { selectedTab }, set: { selectedTab = $0 }),
            updater: updater,
            appName: "OPL Fleet Bridge",
            onSendAction: { _ in },
            onToggleCooperation: { _ in },
            onToggleNotifications: { _ in },
            onRefresh: {},
            onQuit: {},
            onOpenServicePluginWebUI: { _ in },
            maxPopoverHeight: limit
        ) {
            EmptyView()
        }
        let host = NSHostingView(rootView: popover)
        XCTAssertLessThanOrEqual(host.fittingSize.width, 408.5)
        XCTAssertLessThanOrEqual(host.fittingSize.height, limit + 0.5)

        let window = NSWindow(
            contentRect: NSRect(x: 0, y: 0, width: 408, height: limit),
            styleMask: .borderless,
            backing: .buffered,
            defer: false
        )
        window.contentView = host
        host.layoutSubtreeIfNeeded()
        let scroll = try XCTUnwrap(scrollView(in: host))
        let docView = try XCTUnwrap(scroll.documentView)
        XCTAssertLessThanOrEqual(docView.frame.width, 408.5)
        assertSubviewsStayWithinHorizontalBounds(of: host, root: host, maxWidth: 408, context: "services-host")
        assertSubviewsStayWithinHorizontalBounds(of: docView, root: docView, maxWidth: 408, context: "services-doc")
    }

    @MainActor
    private func assertSubviewsStayWithinHorizontalBounds(
        of view: NSView,
        root: NSView,
        maxWidth: CGFloat,
        context: String
    ) {
        if !view.isHidden, view.alphaValue > 0.01, view.bounds.width > 1, view.bounds.height > 1 {
            let rect = root.convert(view.bounds, from: view)
            // Shadow/focus rings on NSScroller, NSVisualEffectView, or macOS 15 _NSShapeHitTestingView may bleed <= 3pt; content overflow is >= 10pt.
            XCTAssertGreaterThanOrEqual(
                rect.minX,
                -4.0,
                "[\(context)] Subview \(type(of: view)) overflowed left edge: frame=\(rect)"
            )
            XCTAssertLessThanOrEqual(
                rect.maxX,
                maxWidth + 4.0,
                "[\(context)] Subview \(type(of: view)) overflowed right edge: frame=\(rect)"
            )
        }
        if view is NSScrollView {
            return
        }
        for child in view.subviews {
            assertSubviewsStayWithinHorizontalBounds(of: child, root: root, maxWidth: maxWidth, context: context)
        }
    }

    @MainActor private func scrollView(in view: NSView) -> NSScrollView? {
        if let scroll = view as? NSScrollView { return scroll }
        for child in view.subviews {
            if let scroll = scrollView(in: child) { return scroll }
        }
        return nil
    }
}
