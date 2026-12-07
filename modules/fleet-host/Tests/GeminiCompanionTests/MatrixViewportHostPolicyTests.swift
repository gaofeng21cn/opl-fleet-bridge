import BridgePanels
import Foundation
import XCTest

final class MatrixViewportHostPolicyTests: XCTestCase {
    func testAllowedInAppNavigationURL() {
        XCTAssertTrue(MatrixViewportHostPolicy.isAllowedInAppNavigationURL(URL(string: "http://127.0.0.1:38475/matrix")!))
        XCTAssertTrue(MatrixViewportHostPolicy.isAllowedInAppNavigationURL(URL(string: "http://LOCALHOST:38475/matrix?token=abc")!))
        XCTAssertTrue(MatrixViewportHostPolicy.isAllowedInAppNavigationURL(URL(string: "http://[::1]:38475/matrix")!))
        XCTAssertTrue(MatrixViewportHostPolicy.isAllowedInAppNavigationURL(URL(string: "about:blank")!))

        XCTAssertFalse(MatrixViewportHostPolicy.isAllowedInAppNavigationURL(URL(string: "https://example.com")!))
        XCTAssertFalse(MatrixViewportHostPolicy.isAllowedInAppNavigationURL(URL(string: "file:///etc/passwd")!))
        XCTAssertFalse(MatrixViewportHostPolicy.isAllowedInAppNavigationURL(URL(string: "javascript:alert(1)")!))
    }

    func testParseBridgeAction() {
        XCTAssertEqual(
            MatrixViewportHostPolicy.parseBridgeAction(body: ["action": "toggleFullscreen"]),
            .toggleFullscreen
        )
        XCTAssertEqual(
            MatrixViewportHostPolicy.parseBridgeAction(body: ["action": "enterFullscreen"]),
            .enterFullscreen
        )
        XCTAssertEqual(
            MatrixViewportHostPolicy.parseBridgeAction(body: ["action": "exitFullscreen"]),
            .exitFullscreen
        )
        XCTAssertEqual(
            MatrixViewportHostPolicy.parseBridgeAction(body: ["action": "copyText", "text": "http://127.0.0.1:38475/matrix"]),
            .copyText("http://127.0.0.1:38475/matrix")
        )
        XCTAssertNil(MatrixViewportHostPolicy.parseBridgeAction(body: ["action": "copyText", "text": ""]))
        XCTAssertNil(MatrixViewportHostPolicy.parseBridgeAction(body: ["action": "copyText"]))

        let extURL = URL(string: "https://github.com/gaofeng21cn")!
        XCTAssertEqual(
            MatrixViewportHostPolicy.parseBridgeAction(body: ["action": "openExternal", "url": extURL.absoluteString]),
            .openExternal(extURL)
        )
        XCTAssertNil(MatrixViewportHostPolicy.parseBridgeAction(body: ["action": "openExternal", "url": "javascript:alert(1)"]))
        XCTAssertNil(MatrixViewportHostPolicy.parseBridgeAction(body: ["action": "openExternal", "url": "file:///tmp/a"]))
        XCTAssertNil(MatrixViewportHostPolicy.parseBridgeAction(body: ["action": "unknown"]))
        XCTAssertNil(MatrixViewportHostPolicy.parseBridgeAction(body: "invalid"))
    }

    func testFullscreenSafeTopInset() {
        XCTAssertEqual(MatrixViewportHostPolicy.fullscreenSafeTopInset(screenSafeTop: 0), 0)
        XCTAssertEqual(MatrixViewportHostPolicy.fullscreenSafeTopInset(screenSafeTop: -12), 0)
        XCTAssertEqual(MatrixViewportHostPolicy.fullscreenSafeTopInset(screenSafeTop: .nan), 0)
        XCTAssertEqual(MatrixViewportHostPolicy.fullscreenSafeTopInset(screenSafeTop: .infinity), 0)
        XCTAssertEqual(MatrixViewportHostPolicy.fullscreenSafeTopInset(screenSafeTop: 37.0), 37)
        XCTAssertEqual(MatrixViewportHostPolicy.fullscreenSafeTopInset(screenSafeTop: 37.2), 38)
    }

    func testDefaultWindowFrame() {
        let largeVisible = NSRect(x: 0, y: 25, width: 2560, height: 1415)
        let largeFrame = MatrixViewportHostPolicy.defaultWindowFrame(visibleFrame: largeVisible)
        XCTAssertEqual(largeFrame.width, 1520)
        XCTAssertEqual(largeFrame.height, 940)
        XCTAssertEqual(largeFrame.origin.x, 520)
        XCTAssertEqual(largeFrame.origin.y, 262)
        XCTAssertTrue(largeVisible.contains(largeFrame))

        let smallVisible = NSRect(x: 10, y: 20, width: 800, height: 500)
        let smallFrame = MatrixViewportHostPolicy.defaultWindowFrame(visibleFrame: smallVisible)
        XCTAssertEqual(smallFrame.width, 800)
        XCTAssertEqual(smallFrame.height, 500)
        XCTAssertEqual(smallFrame.origin.x, 10)
        XCTAssertEqual(smallFrame.origin.y, 20)
        XCTAssertTrue(smallVisible.contains(smallFrame))

        let laptopVisible = NSRect(x: 0, y: 38, width: 1512, height: 910)
        let laptopFrame = MatrixViewportHostPolicy.defaultWindowFrame(visibleFrame: laptopVisible)
        XCTAssertEqual(laptopFrame.width, 1512 * 0.84, accuracy: 0.01)
        XCTAssertEqual(laptopFrame.height, 910 * 0.84, accuracy: 0.01)
        XCTAssertTrue(laptopVisible.contains(laptopFrame))
    }

    func testLegacyBridgeFallbackScriptContainsRequiredHooks() {
        let script = MatrixViewportHostPolicy.legacyBridgeFallbackScript
        XCTAssertTrue(script.contains("__oplMatrixSetFullscreenState"))
        XCTAssertTrue(script.contains("matrixHost"))
        XCTAssertTrue(script.contains("toggleFullscreen"))
        XCTAssertTrue(script.contains("exitFullscreen"))
    }
}
