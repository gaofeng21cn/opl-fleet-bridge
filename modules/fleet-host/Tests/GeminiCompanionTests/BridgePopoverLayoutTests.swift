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

    @MainActor private func scrollView(in view: NSView) -> NSScrollView? {
        if let scroll = view as? NSScrollView { return scroll }
        for child in view.subviews {
            if let scroll = scrollView(in: child) { return scroll }
        }
        return nil
    }
}
