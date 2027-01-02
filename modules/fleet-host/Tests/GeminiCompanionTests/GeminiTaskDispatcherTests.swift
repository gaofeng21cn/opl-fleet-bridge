import BridgePanels
import Darwin
import Foundation
import XCTest

final class GeminiTaskDispatcherTests: XCTestCase {
    func testEvaluatorMatchesEnglishComposerAndButtons() {
        let root = GeminiAXNode(
            role: "AXWindow",
            children: [
                GeminiAXNode(
                    role: "AXGroup",
                    identifier: "sidebar-root",
                    children: [
                        GeminiAXNode(role: "AXTextField", subrole: "AXSearchField", label: "Search chats", isSettable: true, refIndex: 0),
                        GeminiAXNode(role: "AXButton", title: "New chat", identifier: "new-chat-btn", actions: ["AXPress"], refIndex: 1),
                    ]
                ),
                GeminiAXNode(
                    role: "AXGroup",
                    identifier: "chat-transcript",
                    children: [
                        GeminiAXNode(role: "AXStaticText", value: "Hello from Gemini"),
                    ]
                ),
                GeminiAXNode(
                    role: "AXGroup",
                    identifier: "composer-container",
                    children: [
                        GeminiAXNode(role: "AXTextArea", value: "", identifier: "composer-input", isSettable: true, refIndex: 2),
                        GeminiAXNode(role: "AXButton", title: "Gemini 4 Carbon", identifier: "model-selector", actions: ["AXPress"], refIndex: 3),
                        GeminiAXNode(role: "AXButton", title: "Send", identifier: "composer-send", enabled: false, actions: ["AXPress"], refIndex: 4),
                    ]
                ),
            ]
        )

        let eval = GeminiComposerEvaluator.evaluate(root: root)
        XCTAssertEqual(eval.composer?.refIndex, 2)
        XCTAssertEqual(eval.composer?.isEmpty, true)
        XCTAssertEqual(eval.composer?.isSettable, true)
        XCTAssertEqual(eval.sendButton?.refIndex, 4)
        XCTAssertEqual(eval.sendButton?.enabled, false)
        XCTAssertNil(eval.stopButton)
        XCTAssertFalse(eval.isGenerating)
        XCTAssertEqual(eval.newChatButton?.refIndex, 1)
        XCTAssertEqual(eval.modelButton?.refIndex, 3)
        XCTAssertEqual(eval.modelLabel, "Gemini 4 Carbon")
        XCTAssertFalse(eval.isAntigravityTab)
        XCTAssertEqual(eval.recentTextTail, "Hello from Gemini")
    }

    func testEvaluatorDetectsAntigravityTabAndChineseLiveLabels() {
        let root = GeminiAXNode(
            role: "AXWindow",
            children: [
                GeminiAXNode(role: "AXRadioButton", title: "Antigravity", value: "1", identifier: "mode-antigravity", actions: ["AXPress"], refIndex: 0),
                GeminiAXNode(role: "AXButton", title: "发起新对话", actions: ["AXPress"], refIndex: 1),
                GeminiAXNode(role: "AXButton", title: "Neon，选择模型", actions: ["AXPress"], refIndex: 2),
                GeminiAXNode(role: "AXTextArea", value: "", isSettable: true, refIndex: 3),
                GeminiAXNode(role: "AXButton", title: "发送提示", enabled: true, actions: ["AXPress"], refIndex: 4),
            ]
        )

        let eval = GeminiComposerEvaluator.evaluate(root: root)
        XCTAssertTrue(eval.isAntigravityTab)
        XCTAssertEqual(eval.newChatButton?.refIndex, 1)
        XCTAssertEqual(eval.modelButton?.refIndex, 2)
        XCTAssertEqual(eval.modelLabel, "Neon，选择模型")
        XCTAssertEqual(eval.sendButton?.refIndex, 4)
    }

    func testTabStopModelSelectorIsNotMistakenForStopButton() {
        let root = GeminiAXNode(
            role: "AXWindow",
            children: [
                GeminiAXNode(role: "AXTextArea", label: "接下来做什么？", value: "", isSettable: true, refIndex: 0),
                GeminiAXNode(role: "AXButton", label: "Carbon，选择模型", identifier: "tab_stop_model_selector", actions: ["AXPress"], refIndex: 1),
                GeminiAXNode(role: "AXButton", label: "使用麦克风 (⌘D)", identifier: "mic_button", actions: ["AXPress"], refIndex: 2),
                GeminiAXNode(role: "AXTextArea", value: "readonly transcript", isSettable: false, refIndex: 3),
            ]
        )

        let eval = GeminiComposerEvaluator.evaluate(root: root)
        XCTAssertEqual(eval.composer?.refIndex, 0)
        XCTAssertFalse(eval.isGenerating)
        XCTAssertNil(eval.stopButton)
        XCTAssertEqual(eval.modelButton?.refIndex, 1)
        XCTAssertEqual(eval.modelLabel, "Carbon，选择模型")
    }

    func testEvaluatorMatchesChineseControlsAndDetectsGenerating() {
        let root = GeminiAXNode(
            role: "AXWindow",
            children: [
                GeminiAXNode(role: "AXButton", title: "新建对话", actions: ["AXPress"], refIndex: 0),
                GeminiAXNode(role: "AXTextArea", label: "向 Gemini 提问", value: "未发出的草稿", isSettable: true, refIndex: 1),
                GeminiAXNode(role: "AXButton", title: "停止生成", actions: ["AXPress"], refIndex: 2),
                GeminiAXNode(role: "AXButton", title: "发送反馈", actions: ["AXPress"], refIndex: 3),
            ]
        )

        let eval = GeminiComposerEvaluator.evaluate(root: root)
        XCTAssertEqual(eval.composer?.refIndex, 1)
        XCTAssertEqual(eval.composer?.isEmpty, false)
        XCTAssertEqual(eval.stopButton?.refIndex, 2)
        XCTAssertTrue(eval.isGenerating)
        XCTAssertEqual(eval.newChatButton?.refIndex, 0)
        XCTAssertNil(eval.sendButton)
    }

    func testIsNewChatMenuItemTitleMatchesLocalizedAndExcludesMiniChat() {
        XCTAssertTrue(GeminiTaskDispatcher.isNewChatMenuItemTitle("发起新对话"))
        XCTAssertTrue(GeminiTaskDispatcher.isNewChatMenuItemTitle("新建对话"))
        XCTAssertTrue(GeminiTaskDispatcher.isNewChatMenuItemTitle("New Chat"))
        XCTAssertTrue(GeminiTaskDispatcher.isNewChatMenuItemTitle("New Conversation…"))
        XCTAssertFalse(GeminiTaskDispatcher.isNewChatMenuItemTitle("打开迷你对话"))
        XCTAssertFalse(GeminiTaskDispatcher.isNewChatMenuItemTitle("Open Mini Chat"))
        XCTAssertFalse(GeminiTaskDispatcher.isNewChatMenuItemTitle("关闭"))
        XCTAssertFalse(GeminiTaskDispatcher.isNewChatMenuItemTitle("Close Window"))
        XCTAssertFalse(GeminiTaskDispatcher.isNewChatMenuItemTitle(""))
    }

    func testConstantTimeEqualAndAtomicClaimAndRecovery() throws {
        XCTAssertTrue(GeminiTaskDispatcherIPC.constantTimeEqual("abc123", "abc123"))
        XCTAssertFalse(GeminiTaskDispatcherIPC.constantTimeEqual("abc123", "abc124"))
        XCTAssertFalse(GeminiTaskDispatcherIPC.constantTimeEqual("abc", "abcd"))
        XCTAssertFalse(GeminiTaskDispatcherIPC.constantTimeEqual("", ""))

        let tmpRoot = FileManager.default.temporaryDirectory
            .appendingPathComponent("gemini-disp-test-\(UUID().uuidString)")
        let reqDir = tmpRoot.appendingPathComponent("req", isDirectory: true)
        let resDir = tmpRoot.appendingPathComponent("res", isDirectory: true)
        defer { try? FileManager.default.removeItem(at: tmpRoot) }

        let reqURL = reqDir.appendingPathComponent("task1.json")
        try GeminiTaskDispatcherIPC.writeDataAtomically(Data("{\"action\":\"inspect\"}".utf8), to: reqURL)

        let claim = GeminiTaskDispatcherIPC.claimNextRequest(at: reqURL, myPid: 999_999)
        XCTAssertNotNil(claim)
        XCTAssertEqual(claim?.originalName, "task1.json")
        XCTAssertFalse(FileManager.default.fileExists(atPath: reqURL.path))
        XCTAssertTrue(FileManager.default.fileExists(atPath: claim!.inflightURL.path))

        // Live pid must not be stolen
        GeminiTaskDispatcherIPC.recoverOrphanedInflight(reqDir: reqDir, resDir: resDir, isPidAlive: { _ in true })
        XCTAssertFalse(FileManager.default.fileExists(atPath: reqURL.path))

        // Dead pid restores request cleanly
        GeminiTaskDispatcherIPC.recoverOrphanedInflight(reqDir: reqDir, resDir: resDir, isPidAlive: { _ in false })
        XCTAssertTrue(FileManager.default.fileExists(atPath: reqURL.path))
        XCTAssertFalse(FileManager.default.fileExists(atPath: claim!.inflightURL.path))
    }

    func testAXUnixSocketServerSetsPermissionsHandlesTimeoutAndBrokenPipe() throws {
        let tmpRoot = FileManager.default.temporaryDirectory
            .appendingPathComponent("ax-uds-\(UUID().uuidString.prefix(8))")
        let sockPath = tmpRoot.appendingPathComponent("nested/bridge.sock").path
        defer { try? FileManager.default.removeItem(at: tmpRoot) }

        let server = AXUnixSocketServer(socketPath: sockPath, ioTimeoutSeconds: 0.25) { req in
            if req == Data("slow".utf8) {
                usleep(300_000)
            }
            return Data("{\"ok\":true}".utf8)
        }
        XCTAssertTrue(server.start())
        defer { server.stop() }

        var parentSt = stat()
        XCTAssertEqual(Darwin.lstat((sockPath as NSString).deletingLastPathComponent, &parentSt), 0)
        XCTAssertEqual(parentSt.st_mode & 0o777, 0o700)

        var sockSt = stat()
        XCTAssertEqual(Darwin.lstat(sockPath, &sockSt), 0)
        XCTAssertEqual(sockSt.st_mode & 0o777, 0o600)

        func connectClient() -> Int32 {
            let fd = Darwin.socket(AF_UNIX, SOCK_STREAM, 0)
            XCTAssertGreaterThanOrEqual(fd, 0)
            var addr = sockaddr_un()
            addr.sun_family = sa_family_t(AF_UNIX)
            let bytes = sockPath.utf8CString
            bytes.withUnsafeBufferPointer { src in
                withUnsafeMutablePointer(to: &addr.sun_path) { dstPtr in
                    let dst = UnsafeMutableRawPointer(dstPtr).assumingMemoryBound(to: CChar.self)
                    dst.initialize(from: src.baseAddress!, count: src.count)
                }
            }
            let rc = withUnsafePointer(to: &addr) { ptr in
                ptr.withMemoryRebound(to: sockaddr.self, capacity: 1) {
                    Darwin.connect(fd, $0, socklen_t(MemoryLayout<sockaddr_un>.size))
                }
            }
            XCTAssertEqual(rc, 0)
            return fd
        }

        // 1. Half-open client sending partial payload without newline times out without stalling server
        let halfOpen = connectClient()
        let partial = Data("partial".utf8)
        partial.withUnsafeBytes { _ = Darwin.write(halfOpen, $0.baseAddress, partial.count) }
        Thread.sleep(forTimeInterval: 0.45)
        Darwin.close(halfOpen)

        // 2. Client disconnecting before slow response must not kill the server with SIGPIPE
        let earlyClose = connectClient()
        let slowReq = Data("slow\n".utf8)
        slowReq.withUnsafeBytes { _ = Darwin.write(earlyClose, $0.baseAddress, slowReq.count) }
        Darwin.close(earlyClose)
        Thread.sleep(forTimeInterval: 0.4)

        // 3. Subsequent normal request still succeeds
        let normal = connectClient()
        defer { Darwin.close(normal) }
        let req = Data("ping\n".utf8)
        req.withUnsafeBytes { _ = Darwin.write(normal, $0.baseAddress, req.count) }
        var buf = [UInt8](repeating: 0, count: 128)
        let n = Darwin.read(normal, &buf, buf.count)
        XCTAssertGreaterThan(n, 0)
        XCTAssertEqual(String(decoding: buf[0..<n], as: UTF8.self), "{\"ok\":true}\n")
    }
}
