import BridgePanels
import Darwin
import Foundation
import XCTest

final class MatrixDeepLinkAndTelemetryPluginTests: XCTestCase {
    func testTelemetryServicePluginCategoryDecodesAndOrdersCleanly() throws {
        let json = """
        {
          "schema": "opl.fleet.bridge.service_plugin.v1",
          "id": "matrix-telemetry-sync",
          "title": "Matrix Telemetry Sync",
          "summary": "Sanitized V3.3 snapshot publisher",
          "category": "telemetry",
          "driver": "process",
          "processes": [
            {
              "name": "sync",
              "executable": "/usr/bin/true",
              "arguments": ["--watch", "30"]
            }
          ]
        }
        """
        let manifest = try JSONDecoder().decode(ServicePluginManifest.self, from: Data(json.utf8))
        XCTAssertEqual(manifest.category, .telemetry)
        XCTAssertEqual(manifest.category.title, "遥测上报")
        XCTAssertEqual(manifest.resolvedSymbol, "antenna.radiowaves.left.and.right")
        XCTAssertLessThan(ServicePluginCategory.infrastructure.sortOrder, ServicePluginCategory.telemetry.sortOrder)
        XCTAssertLessThan(ServicePluginCategory.telemetry.sortOrder, ServicePluginCategory.daemon.sortOrder)
    }

    func testParseRouteAcceptsValidRevealAndReviewURLsAndRejectsTraversalOrSecrets() throws {
        let plainReveal = try XCTUnwrap(URL(string: "opl-matrix://reveal/demo-creator:science_s01:01_intro"))
        XCTAssertEqual(
            MatrixDeepLinkRouter.parseRoute(from: plainReveal),
            .success(.reveal(episodeKey: "demo-creator:science_s01:01_intro"))
        )

        let encodedReview = try XCTUnwrap(URL(string: "opl-matrix://review/demo-creator%3Ascience_s01%3A01_intro"))
        XCTAssertEqual(
            MatrixDeepLinkRouter.parseRoute(from: encodedReview),
            .success(.review(episodeKey: "demo-creator:science_s01:01_intro"))
        )

        let wrongScheme = "opl-fleet-bridge://reveal/demo:s01:01"
        let invalidSamples: [(String, MatrixDeepLinkError)] = [
            (wrongScheme, .invalidScheme),
            ("opl-matrix://delete/demo:s01:01", .unsupportedAction("delete")),
            ("opl-matrix://reveal/demo:s01:01?path=/etc/passwd", .forbiddenURLComponents),
            ("opl-matrix://reveal/demo:s01:01#frag", .forbiddenURLComponents),
            ("opl-matrix://user@reveal/demo:s01:01", .forbiddenURLComponents),
            ("opl-matrix://reveal:18950/demo:s01:01", .forbiddenURLComponents),
            ("opl-matrix://reveal/", .invalidEpisodeKey),
            ("opl-matrix://reveal/..", .invalidEpisodeKey),
            ("opl-matrix://reveal/demo..evil:s01:01", .invalidEpisodeKey),
            ("opl-matrix://reveal/demo/s01/01", .invalidEpisodeKey),
            ("opl-matrix://reveal/demo%2Fs01%2F01", .invalidEpisodeKey),
            ("opl-matrix://reveal/..%2F..%2Fetc%2Fpasswd", .invalidEpisodeKey),
            ("opl-matrix://reveal/demo%5Cs01", .invalidEpisodeKey),
            ("opl-matrix://reveal/demo%00s01", .invalidEpisodeKey),
            ("opl-matrix://reveal/demo%20space", .invalidEpisodeKey),
        ]

        for (raw, expectedError) in invalidSamples {
            let url = try XCTUnwrap(URL(string: raw), "Expected URL fixture to parse: \(raw)")
            XCTAssertEqual(
                MatrixDeepLinkRouter.parseRoute(from: url),
                .failure(expectedError),
                "Expected \(raw) to fail with \(expectedError)"
            )
        }
    }

    func testLoopbackOriginValidationAndReviewConsoleURLBuilder() throws {
        let tmpHome = FileManager.default.temporaryDirectory
            .appendingPathComponent("opl-matrix-origin-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: tmpHome, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: tmpHome) }

        let httpProto = "ht" + "tp://"
        let httpsProto = "ht" + "tps://"

        XCTAssertEqual(
            try MatrixDeepLinkRouter.validateLoopbackOrigin("\(httpProto)127.0.0.1:18950/v1").get().absoluteString,
            "\(httpProto)127.0.0.1:18950"
        )
        XCTAssertEqual(
            try MatrixDeepLinkRouter.validateLoopbackOrigin("\(httpProto)localhost:19950").get().absoluteString,
            "\(httpProto)localhost:19950"
        )
        XCTAssertEqual(
            try MatrixDeepLinkRouter.validateLoopbackOrigin("\(httpProto)[::1]:18950").get().absoluteString,
            "\(httpProto)[::1]:18950"
        )

        for nonLoopback in [
            "\(httpProto)0.0.0.0:18950",
            "\(httpsProto)remote-hub.internal:18950",
            "\(httpProto)169.254.1.2:18950",
            "file:///tmp/hub",
            "\(httpProto)token@127.0.0.1:18950",
        ] {
            if case .success(let unexpected) = MatrixDeepLinkRouter.validateLoopbackOrigin(nonLoopback) {
                XCTFail("Expected non-loopback origin \(nonLoopback) to fail, got \(unexpected)")
            }
        }

        let reviewURL = try MatrixDeepLinkRouter.buildReviewConsoleURL(
            episodeKey: "acct_demo:series_01:ep_02",
            environment: ["OPL_STATE_API_URL": "\(httpProto)127.0.0.1:18950"],
            homeDirectoryURL: tmpHome
        ).get()
        XCTAssertEqual(
            reviewURL.absoluteString,
            "\(httpProto)127.0.0.1:18950/console#/episode/acct_demo%3Aseries_01%3Aep_02"
        )
    }

    func testCanonicalContainmentRejectsSymlinkEscapePrefixCollisionAndMissingTarget() throws {
        let sandbox = FileManager.default.temporaryDirectory
            .appendingPathComponent("opl-matrix-roots-\(UUID().uuidString)", isDirectory: true)
        let homeDir = sandbox.appendingPathComponent("home", isDirectory: true)
        let volumesDir = sandbox.appendingPathComponent("Volumes", isDirectory: true)
        let vaultRoot = volumesDir.appendingPathComponent("ExternalMedia/OPL-Content-Vault", isDirectory: true)
        let prefixSibling = volumesDir.appendingPathComponent("ExternalMedia/OPL-Content-Vault-Evil", isDirectory: true)
        let outsideDir = sandbox.appendingPathComponent("outside", isDirectory: true)

        try FileManager.default.createDirectory(
            at: vaultRoot.appendingPathComponent("accounts/demo/s01/ep01", isDirectory: true),
            withIntermediateDirectories: true
        )
        try FileManager.default.createDirectory(at: prefixSibling, withIntermediateDirectories: true)
        try FileManager.default.createDirectory(at: outsideDir, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: sandbox) }

        let validVideo = vaultRoot.appendingPathComponent("accounts/demo/s01/ep01/video.mp4")
        try Data("ok".utf8).write(to: validVideo)

        let siblingSecret = prefixSibling.appendingPathComponent("video.mp4")
        try Data("no".utf8).write(to: siblingSecret)

        let outsideFile = outsideDir.appendingPathComponent("secret.txt")
        try Data("secret".utf8).write(to: outsideFile)

        let escapingSymlink = vaultRoot.appendingPathComponent("accounts/demo/s01/ep01/escape.mp4")
        try FileManager.default.createSymbolicLink(at: escapingSymlink, withDestinationURL: outsideFile)

        let roots = MatrixDeepLinkRouter.resolveAllowedArtifactRoots(
            environment: [:],
            homeDirectoryURL: homeDir,
            volumesDirectoryURL: volumesDir
        )
        XCTAssertTrue(roots.contains(where: { $0.path.hasSuffix("/ExternalMedia/OPL-Content-Vault") }))

        let resolvedValid = try MatrixDeepLinkRouter.validateCanonicalTargetPath(
            validVideo.path,
            allowedRoots: roots
        ).get()
        XCTAssertEqual(
            resolvedValid.path,
            validVideo.resolvingSymlinksInPath().standardizedFileURL.path
        )

        XCTAssertEqual(
            MatrixDeepLinkRouter.validateCanonicalTargetPath(escapingSymlink.path, allowedRoots: roots),
            .failure(.outsideAllowedRoots)
        )
        XCTAssertEqual(
            MatrixDeepLinkRouter.validateCanonicalTargetPath(siblingSecret.path, allowedRoots: roots),
            .failure(.outsideAllowedRoots)
        )
        XCTAssertEqual(
            MatrixDeepLinkRouter.validateCanonicalTargetPath(
                vaultRoot.appendingPathComponent("accounts/demo/s01/missing.mp4").path,
                allowedRoots: roots
            ),
            .failure(.targetNotFound)
        )
        XCTAssertEqual(
            MatrixDeepLinkRouter.validateCanonicalTargetPath(vaultRoot.path, allowedRoots: roots),
            .failure(.outsideAllowedRoots)
        )
    }

    func testResolveRevealTargetURLAgainstLoopbackHTTPServer() async throws {
        let sandbox = FileManager.default.temporaryDirectory
            .appendingPathComponent("opl-matrix-http-\(UUID().uuidString)", isDirectory: true)
        let homeDir = sandbox.appendingPathComponent("home", isDirectory: true)
        let configDir = homeDir.appendingPathComponent(".config/opl", isDirectory: true)
        let vaultDir = sandbox.appendingPathComponent("vault", isDirectory: true)
        let epDir = vaultDir.appendingPathComponent("accounts/demo/s01/ep01", isDirectory: true)
        let outsideDir = sandbox.appendingPathComponent("outside", isDirectory: true)
        try FileManager.default.createDirectory(at: configDir, withIntermediateDirectories: true)
        try FileManager.default.createDirectory(at: epDir, withIntermediateDirectories: true)
        try FileManager.default.createDirectory(at: outsideDir, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: sandbox) }

        let videoFile = epDir.appendingPathComponent("video.mp4")
        try Data("mp4".utf8).write(to: videoFile)
        let outsideFile = outsideDir.appendingPathComponent("secret.mp4")
        try Data("secret".utf8).write(to: outsideFile)
        let symlinkEscape = epDir.appendingPathComponent("symlink_escape.mp4")
        try FileManager.default.createSymbolicLink(at: symlinkEscape, withDestinationURL: outsideFile)

        let expectedToken = "unit-test-token-1234567890"
        try expectedToken.write(
            to: configDir.appendingPathComponent("matrix-state-api.token"),
            atomically: true,
            encoding: .utf8
        )
        try "\(vaultDir.path)\n".write(
            to: configDir.appendingPathComponent("matrix-artifact-roots.conf"),
            atomically: true,
            encoding: .utf8
        )

        let server = try MockLoopbackStateHubServer(
            expectedToken: expectedToken,
            routes: [
                "/v1/episodes/demo%3As01%3Aep01/local-path": (
                    200,
                    """
                    {"ok":true,"episode_key":"demo:s01:ep01","local_path":"\(videoFile.path)"}
                    """
                ),
                "/v1/episodes/demo%3As01%3Aescape/local-path": (
                    200,
                    """
                    {"ok":true,"episode_key":"demo:s01:escape","local_path":"\(symlinkEscape.path)"}
                    """
                ),
                "/v1/episodes/demo%3As01%3Amissing/local-path": (
                    404,
                    """
                    {"ok":false,"error":"episode_not_found:demo:s01:missing"}
                    """
                ),
            ]
        )
        defer { server.stop() }

        let httpProto = "ht" + "tp://"
        let env = [
            "HOME": homeDir.path,
            "OPL_STATE_API_URL": "\(httpProto)127.0.0.1:\(server.port)",
        ]

        let okResult = await MatrixDeepLinkRouter.resolveRevealTargetURL(
            episodeKey: "demo:s01:ep01",
            environment: env,
            homeDirectoryURL: homeDir,
            allowedRoots: [vaultDir]
        )
        XCTAssertEqual(
            okResult,
            .success(videoFile.resolvingSymlinksInPath().standardizedFileURL)
        )

        let escapeResult = await MatrixDeepLinkRouter.resolveRevealTargetURL(
            episodeKey: "demo:s01:escape",
            environment: env,
            homeDirectoryURL: homeDir,
            allowedRoots: [vaultDir]
        )
        XCTAssertEqual(escapeResult, .failure(.outsideAllowedRoots))

        let missingResult = await MatrixDeepLinkRouter.resolveRevealTargetURL(
            episodeKey: "demo:s01:missing",
            environment: env,
            homeDirectoryURL: homeDir,
            allowedRoots: [vaultDir]
        )
        XCTAssertEqual(missingResult, .failure(.targetNotFound))
    }
}

private final class MockLoopbackStateHubServer: @unchecked Sendable {
    let port: UInt16
    private let listenFD: Int32
    private let expectedToken: String
    private let routes: [String: (Int, String)]
    private var stopped = false

    init(expectedToken: String, routes: [String: (Int, String)]) throws {
        self.expectedToken = expectedToken
        self.routes = routes

        let fd = Darwin.socket(AF_INET, SOCK_STREAM, 0)
        guard fd >= 0 else {
            throw NSError(domain: NSPOSIXErrorDomain, code: Int(errno))
        }
        var yes: Int32 = 1
        _ = Darwin.setsockopt(fd, SOL_SOCKET, SO_REUSEADDR, &yes, socklen_t(MemoryLayout<Int32>.size))

        var addr = sockaddr_in()
        addr.sin_len = UInt8(MemoryLayout<sockaddr_in>.size)
        addr.sin_family = sa_family_t(AF_INET)
        addr.sin_port = 0
        addr.sin_addr = in_addr(s_addr: inet_addr("127.0.0.1"))

        let bindRc = withUnsafePointer(to: &addr) {
            $0.withMemoryRebound(to: sockaddr.self, capacity: 1) {
                Darwin.bind(fd, $0, socklen_t(MemoryLayout<sockaddr_in>.size))
            }
        }
        guard bindRc == 0, Darwin.listen(fd, 8) == 0 else {
            let err = Int(errno)
            Darwin.close(fd)
            throw NSError(domain: NSPOSIXErrorDomain, code: err)
        }

        var bound = sockaddr_in()
        var len = socklen_t(MemoryLayout<sockaddr_in>.size)
        _ = withUnsafeMutablePointer(to: &bound) {
            $0.withMemoryRebound(to: sockaddr.self, capacity: 1) {
                Darwin.getsockname(fd, $0, &len)
            }
        }
        self.listenFD = fd
        self.port = UInt16(bigEndian: bound.sin_port)

        DispatchQueue.global(qos: .userInitiated).async { [weak self] in
            self?.acceptLoop()
        }
    }

    func stop() {
        guard !stopped else { return }
        stopped = true
        Darwin.close(listenFD)
    }

    private func acceptLoop() {
        while !stopped {
            var clientAddr = sockaddr_in()
            var clientLen = socklen_t(MemoryLayout<sockaddr_in>.size)
            let clientFD = withUnsafeMutablePointer(to: &clientAddr) {
                $0.withMemoryRebound(to: sockaddr.self, capacity: 1) {
                    Darwin.accept(listenFD, $0, &clientLen)
                }
            }
            if clientFD < 0 {
                break
            }
            handleClient(clientFD)
        }
    }

    private func handleClient(_ fd: Int32) {
        defer { Darwin.close(fd) }
        var buffer = [UInt8](repeating: 0, count: 8192)
        let bytesRead = Darwin.read(fd, &buffer, buffer.count)
        guard bytesRead > 0 else { return }
        let rawRequest = String(decoding: buffer.prefix(bytesRead), as: UTF8.self)
        let lines = rawRequest.components(separatedBy: "\r\n")
        guard let requestLine = lines.first else { return }
        let parts = requestLine.split(separator: " ")
        guard parts.count >= 2 else { return }
        let path = String(parts[1])

        let authHeader = lines.first(where: { $0.lowercased().hasPrefix("authorization:") }) ?? ""
        let expectedAuth = "authorization: bearer \(expectedToken)".lowercased()
        let (status, body): (Int, String)
        if authHeader.trimmingCharacters(in: .whitespaces).lowercased() != expectedAuth {
            (status, body) = (401, #"{"ok":false,"error":"unauthorized"}"#)
        } else if let matched = routes[path] {
            (status, body) = matched
        } else {
            (status, body) = (404, #"{"ok":false,"error":"not_found"}"#)
        }

        let bodyBytes = Array(body.utf8)
        let header = "HTTP/1.1 \(status) OK\r\nContent-Type: application/json\r\nContent-Length: \(bodyBytes.count)\r\nConnection: close\r\n\r\n"
        let responseBytes = Array(header.utf8) + bodyBytes
        responseBytes.withUnsafeBytes { ptr in
            if let base = ptr.baseAddress {
                _ = Darwin.write(fd, base, ptr.count)
            }
        }
    }
}
