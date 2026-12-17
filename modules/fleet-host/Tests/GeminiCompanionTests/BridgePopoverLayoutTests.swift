import AppKit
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

    @MainActor private func scrollView(in view: NSView) -> NSScrollView? {
        if let scroll = view as? NSScrollView { return scroll }
        for child in view.subviews {
            if let scroll = scrollView(in: child) { return scroll }
        }
        return nil
    }
}
