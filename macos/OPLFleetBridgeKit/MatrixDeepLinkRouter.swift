#if os(macOS)
import Foundation
import OPLMacMenuBarKit

public enum MatrixDeepLinkRoute: Equatable, Sendable {
    case reveal(episodeKey: String)
    case review(episodeKey: String)

    public var episodeKey: String {
        switch self {
        case .reveal(let key), .review(let key):
            return key
        }
    }
}

public enum MatrixDeepLinkError: Error, Equatable, Sendable {
    case invalidScheme
    case unsupportedAction(String)
    case forbiddenURLComponents
    case invalidEpisodeKey
    case nonLoopbackOriginRejected(String)
    case missingBearerToken
    case stateHubUnreachable(String)
    case stateHubRejected(statusCode: Int, code: String)
    case outsideAllowedRoots
    case targetNotFound

    public var userFacingMessage: String {
        switch self {
        case .invalidScheme:
            return "无法识别的协议：仅支持 opl-matrix://"
        case .unsupportedAction(let action):
            return "不支持的审片动作：\(action.isEmpty ? "(空)" : action)"
        case .forbiddenURLComponents:
            return "已拦截深链：opl-matrix:// 不允许携带查询参数、凭据或自定义端口"
        case .invalidEpisodeKey:
            return "已拦截深链：剧集标识（episode_key）格式不合法"
        case .nonLoopbackOriginRejected:
            return "已拦截深链：本地状态中枢地址仅允许回环接口（127.0.0.1 / localhost / ::1）"
        case .missingBearerToken:
            return "未找到本机状态中枢访问令牌（matrix-state-api.token）"
        case .stateHubUnreachable(let detail):
            return "无法连接本机状态中枢（127.0.0.1:18950）：\(detail)"
        case .stateHubRejected(let statusCode, let code):
            let suffix = code.isEmpty ? "" : " · \(code)"
            return "状态中枢拒绝解析剧集路径（HTTP \(statusCode)\(suffix)）"
        case .outsideAllowedRoots:
            return "安全拦截：目标产物路径不在允许的本机产物根目录白名单内"
        case .targetNotFound:
            return "未在本机产物库中找到该剧集对应的文件或目录"
        }
    }
}

public enum MatrixDeepLinkRouter {
    public static let scheme = "opl-matrix"
    public static let defaultLoopbackOrigin = "http://127.0.0.1:18950"

    private static let unreservedCharacters = CharacterSet(
        charactersIn: "ABCDEFGHIJKLMNOPQRSTUVWXYZabcdefghijklmnopqrstuvwxyz0123456789-._~"
    )

    public static func encodeEpisodeKeyComponent(_ episodeKey: String) -> String {
        episodeKey.addingPercentEncoding(withAllowedCharacters: unreservedCharacters) ?? episodeKey
    }

    public static func isValidEpisodeKey(_ candidate: String) -> Bool {
        guard !candidate.isEmpty, candidate.utf8.count <= 256 else {
            return false
        }
        if candidate == "." || candidate == ".." || candidate.contains("..") {
            return false
        }
        var isFirst = true
        for scalar in candidate.unicodeScalars {
            let v = scalar.value
            let isAlphaNum = (v >= 0x30 && v <= 0x39)
                || (v >= 0x41 && v <= 0x5A)
                || (v >= 0x61 && v <= 0x7A)
            if isFirst {
                guard isAlphaNum else { return false }
                isFirst = false
                continue
            }
            let isPunct = (v == 0x2D) || (v == 0x2E) || (v == 0x3A) || (v == 0x5F) // - . : _
            if !isAlphaNum && !isPunct {
                return false
            }
        }
        return true
    }

    public static func parseRoute(from url: URL) -> Result<MatrixDeepLinkRoute, MatrixDeepLinkError> {
        guard url.scheme?.lowercased() == scheme else {
            return .failure(.invalidScheme)
        }
        guard let components = URLComponents(url: url, resolvingAgainstBaseURL: false) else {
            return .failure(.invalidEpisodeKey)
        }
        if components.user != nil
            || components.password != nil
            || components.port != nil
            || (components.percentEncodedQuery != nil && !(components.percentEncodedQuery ?? "").isEmpty)
            || (components.percentEncodedFragment != nil && !(components.percentEncodedFragment ?? "").isEmpty)
        {
            return .failure(.forbiddenURLComponents)
        }

        let action = (components.host ?? "").lowercased()
        guard action == "reveal" || action == "review" else {
            return .failure(.unsupportedAction(action))
        }

        let encodedPath = components.percentEncodedPath
        guard encodedPath.hasPrefix("/"), encodedPath.count > 1 else {
            return .failure(.invalidEpisodeKey)
        }
        let rawSegment = String(encodedPath.dropFirst())
        let lowerRaw = rawSegment.lowercased()
        // Fail closed before percent-decoding so encoded path separators or NUL bytes cannot smuggle segments.
        if rawSegment.contains("/")
            || rawSegment.contains("\\")
            || lowerRaw.contains("%2f")
            || lowerRaw.contains("%5c")
            || lowerRaw.contains("%00")
        {
            return .failure(.invalidEpisodeKey)
        }
        guard let decoded = rawSegment.removingPercentEncoding, isValidEpisodeKey(decoded) else {
            return .failure(.invalidEpisodeKey)
        }

        return action == "reveal"
            ? .success(.reveal(episodeKey: decoded))
            : .success(.review(episodeKey: decoded))
    }

    public static func resolveLoopbackHubOrigin(
        environment: [String: String] = ProcessInfo.processInfo.environment,
        homeDirectoryURL: URL = URL(fileURLWithPath: NSHomeDirectory(), isDirectory: true),
        fileManager: FileManager = .default
    ) -> Result<URL, MatrixDeepLinkError> {
        let rawCandidate: String = {
            if let envURL = environment["OPL_STATE_API_URL"]?.trimmingCharacters(in: .whitespacesAndNewlines),
               !envURL.isEmpty {
                return envURL
            }
            let urlCandidates = [
                OPLPaths.configDir(slug: "opl", homeDirectory: homeDirectoryURL, environment: environment)
                    .appendingPathComponent("matrix-state-api.url"),
                homeDirectoryURL.appendingPathComponent(".config/opl/matrix-state-api.url"),
            ]
            for fileURL in urlCandidates where fileManager.fileExists(atPath: fileURL.path) {
                if let text = try? String(contentsOf: fileURL, encoding: .utf8)
                    .trimmingCharacters(in: .whitespacesAndNewlines),
                   !text.isEmpty {
                    return text
                }
            }
            return defaultLoopbackOrigin
        }()

        return validateLoopbackOrigin(rawCandidate)
    }

    public static func validateLoopbackOrigin(_ rawOrigin: String) -> Result<URL, MatrixDeepLinkError> {
        let trimmed = rawOrigin.trimmingCharacters(in: .whitespacesAndNewlines)
        guard let components = URLComponents(string: trimmed),
              let scheme = components.scheme?.lowercased(),
              (scheme == "http" || scheme == "https"),
              components.user == nil,
              components.password == nil,
              let rawHost = components.host,
              !rawHost.isEmpty
        else {
            return .failure(.nonLoopbackOriginRejected(trimmed))
        }

        let cleanHost = rawHost
            .trimmingCharacters(in: CharacterSet(charactersIn: "[]"))
            .lowercased()
        guard cleanHost == "127.0.0.1" || cleanHost == "localhost" || cleanHost == "::1" else {
            return .failure(.nonLoopbackOriginRejected(cleanHost))
        }

        var normalized = URLComponents()
        normalized.scheme = scheme
        normalized.percentEncodedHost = cleanHost.contains(":") ? "[\(cleanHost)]" : cleanHost
        normalized.port = components.port
        guard let url = normalized.url else {
            return .failure(.nonLoopbackOriginRejected(trimmed))
        }
        return .success(url)
    }

    public static func resolveBearerToken(
        environment: [String: String] = ProcessInfo.processInfo.environment,
        homeDirectoryURL: URL = URL(fileURLWithPath: NSHomeDirectory(), isDirectory: true),
        fileManager: FileManager = .default
    ) -> String? {
        if let envToken = environment["OPL_STATE_BEARER_TOKEN"]?.trimmingCharacters(in: .whitespacesAndNewlines),
           envToken.count >= 8 {
            return envToken
        }
        let candidates = [
            OPLPaths.configDir(slug: "opl", homeDirectory: homeDirectoryURL, environment: environment)
                .appendingPathComponent("matrix-state-api.token"),
            homeDirectoryURL.appendingPathComponent(".config/opl/matrix-state-api.token"),
            homeDirectoryURL.appendingPathComponent(".opl/autocast-state/state_api_token"),
        ]
        for fileURL in candidates where fileManager.fileExists(atPath: fileURL.path) {
            if let token = try? String(contentsOf: fileURL, encoding: .utf8)
                .trimmingCharacters(in: .whitespacesAndNewlines),
               token.count >= 8 {
                return token
            }
        }
        return nil
    }

    public static func buildReviewConsoleURL(
        episodeKey: String,
        environment: [String: String] = ProcessInfo.processInfo.environment,
        homeDirectoryURL: URL = URL(fileURLWithPath: NSHomeDirectory(), isDirectory: true),
        fileManager: FileManager = .default
    ) -> Result<URL, MatrixDeepLinkError> {
        guard isValidEpisodeKey(episodeKey) else {
            return .failure(.invalidEpisodeKey)
        }
        switch resolveLoopbackHubOrigin(
            environment: environment,
            homeDirectoryURL: homeDirectoryURL,
            fileManager: fileManager
        ) {
        case .failure(let err):
            return .failure(err)
        case .success(let originURL):
            let base = originURL.absoluteString.trimmingCharacters(in: CharacterSet(charactersIn: "/"))
            let encodedKey = encodeEpisodeKeyComponent(episodeKey)
            guard let reviewURL = URL(string: "\(base)/console#/episode/\(encodedKey)") else {
                return .failure(.invalidEpisodeKey)
            }
            return .success(reviewURL)
        }
    }

    public static func resolveAllowedArtifactRoots(
        environment: [String: String] = ProcessInfo.processInfo.environment,
        homeDirectoryURL: URL = URL(fileURLWithPath: NSHomeDirectory(), isDirectory: true),
        volumesDirectoryURL: URL = URL(fileURLWithPath: "/Volumes", isDirectory: true),
        fileManager: FileManager = .default
    ) -> [URL] {
        let home = homeDirectoryURL.path
        var rawPaths: [String] = []

        if let explicitList = environment["OPL_MATRIX_ALLOWED_ARTIFACT_ROOTS"], !explicitList.isEmpty {
            for item in explicitList.components(separatedBy: CharacterSet(charactersIn: ":\n")) {
                let clean = ServicePluginConfigStore.expandTilde(
                    item.trimmingCharacters(in: .whitespacesAndNewlines),
                    home: home
                )
                if clean.hasPrefix("/") {
                    rawPaths.append(clean)
                }
            }
        }

        if let singleRoot = environment["OPL_ARTIFACT_ROOT"]?.trimmingCharacters(in: .whitespacesAndNewlines),
           !singleRoot.isEmpty {
            let clean = ServicePluginConfigStore.expandTilde(singleRoot, home: home)
            if clean.hasPrefix("/") {
                rawPaths.append(clean)
            }
        }

        let confCandidates = [
            OPLPaths.configDir(slug: "opl", homeDirectory: homeDirectoryURL, environment: environment)
                .appendingPathComponent("matrix-artifact-roots.conf"),
            homeDirectoryURL.appendingPathComponent(".config/opl/matrix-artifact-roots.conf"),
        ]
        for confURL in confCandidates where fileManager.fileExists(atPath: confURL.path) {
            if let content = try? String(contentsOf: confURL, encoding: .utf8) {
                for line in content.components(separatedBy: .newlines) {
                    let trimmed = line.trimmingCharacters(in: .whitespacesAndNewlines)
                    guard !trimmed.isEmpty, !trimmed.hasPrefix("#") else { continue }
                    let expanded = ServicePluginConfigStore.expandTilde(trimmed, home: home)
                    if expanded.hasPrefix("/") {
                        rawPaths.append(expanded)
                    }
                }
            }
        }

        rawPaths.append(homeDirectoryURL.appendingPathComponent(".opl/artifacts", isDirectory: true).path)
        rawPaths.append(
            homeDirectoryURL.appendingPathComponent("Library/Application Support/OPL/artifacts", isDirectory: true).path
        )

        if let mountedVolumes = try? fileManager.contentsOfDirectory(
            at: volumesDirectoryURL,
            includingPropertiesForKeys: nil,
            options: [.skipsHiddenFiles]
        ) {
            for volURL in mountedVolumes {
                let vaultURL = volURL.appendingPathComponent("OPL-Content-Vault", isDirectory: true)
                var isDir: ObjCBool = false
                if fileManager.fileExists(atPath: vaultURL.path, isDirectory: &isDir), isDir.boolValue {
                    rawPaths.append(vaultURL.path)
                }
            }
        }

        var seen = Set<String>()
        var urls: [URL] = []
        for path in rawPaths {
            let url = URL(fileURLWithPath: path, isDirectory: true).standardizedFileURL
            guard url.path != "/", seen.insert(url.path).inserted else { continue }
            urls.append(url)
        }
        return urls
    }

    public static func validateCanonicalTargetPath(
        _ rawTargetPath: String,
        allowedRoots: [URL],
        fileManager: FileManager = .default
    ) -> Result<URL, MatrixDeepLinkError> {
        let trimmed = rawTargetPath.trimmingCharacters(in: .whitespacesAndNewlines)
        guard trimmed.hasPrefix("/"), !trimmed.contains("\0") else {
            return .failure(.outsideAllowedRoots)
        }
        guard fileManager.fileExists(atPath: trimmed) else {
            return .failure(.targetNotFound)
        }

        let canonicalTargetURL = URL(fileURLWithPath: trimmed).resolvingSymlinksInPath().standardizedFileURL
        let canonicalTargetPath = canonicalTargetURL.path
        guard fileManager.fileExists(atPath: canonicalTargetPath) else {
            return .failure(.targetNotFound)
        }

        for rootURL in allowedRoots {
            var isDir: ObjCBool = false
            guard fileManager.fileExists(atPath: rootURL.path, isDirectory: &isDir), isDir.boolValue else {
                continue
            }
            let canonicalRootPath = rootURL.resolvingSymlinksInPath().standardizedFileURL.path
            guard canonicalRootPath != "/", canonicalRootPath.count > 1 else {
                continue
            }
            let requiredPrefix = canonicalRootPath.hasSuffix("/") ? canonicalRootPath : canonicalRootPath + "/"
            if canonicalTargetPath.hasPrefix(requiredPrefix) {
                return .success(canonicalTargetURL)
            }
        }

        return .failure(.outsideAllowedRoots)
    }

    private struct LocalPathResponse: Decodable {
        let ok: Bool?
        let error: String?
        let local_path: String?
        let video_path: String?
        let cover_path: String?
        let audio_path: String?
        let manifest_path: String?
        let srt_path: String?
    }

    public static func resolveRevealTargetURL(
        episodeKey: String,
        environment: [String: String] = ProcessInfo.processInfo.environment,
        homeDirectoryURL: URL = URL(fileURLWithPath: NSHomeDirectory(), isDirectory: true),
        allowedRoots: [URL]? = nil,
        timeoutSeconds: TimeInterval = 4.0,
        fileManager: FileManager = .default
    ) async -> Result<URL, MatrixDeepLinkError> {
        guard isValidEpisodeKey(episodeKey) else {
            return .failure(.invalidEpisodeKey)
        }

        let originURL: URL
        switch resolveLoopbackHubOrigin(
            environment: environment,
            homeDirectoryURL: homeDirectoryURL,
            fileManager: fileManager
        ) {
        case .failure(let err):
            return .failure(err)
        case .success(let url):
            originURL = url
        }

        guard let token = resolveBearerToken(
            environment: environment,
            homeDirectoryURL: homeDirectoryURL,
            fileManager: fileManager
        ) else {
            return .failure(.missingBearerToken)
        }

        let base = originURL.absoluteString.trimmingCharacters(in: CharacterSet(charactersIn: "/"))
        let encodedKey = encodeEpisodeKeyComponent(episodeKey)
        guard let endpointURL = URL(string: "\(base)/v1/episodes/\(encodedKey)/local-path") else {
            return .failure(.invalidEpisodeKey)
        }

        var request = URLRequest(
            url: endpointURL,
            cachePolicy: .reloadIgnoringLocalCacheData,
            timeoutInterval: timeoutSeconds
        )
        request.httpMethod = "GET"
        request.setValue("Bearer \(token)", forHTTPHeaderField: "Authorization")
        request.setValue("application/json", forHTTPHeaderField: "Accept")

        let config = URLSessionConfiguration.ephemeral
        config.connectionProxyDictionary = [:]
        config.httpShouldSetCookies = false
        config.timeoutIntervalForRequest = timeoutSeconds
        config.timeoutIntervalForResource = timeoutSeconds
        let session = URLSession(configuration: config)
        defer { session.finishTasksAndInvalidate() }

        let data: Data
        let response: URLResponse
        do {
            (data, response) = try await session.data(for: request)
        } catch {
            return .failure(.stateHubUnreachable(error.localizedDescription))
        }

        guard let http = response as? HTTPURLResponse else {
            return .failure(.stateHubUnreachable("非 HTTP 响应"))
        }

        let payload = try? JSONDecoder().decode(LocalPathResponse.self, from: data)
        guard (200..<300).contains(http.statusCode), payload?.ok != false else {
            let errCode = (payload?.error ?? "").trimmingCharacters(in: .whitespacesAndNewlines)
            if http.statusCode == 404 || errCode.hasPrefix("episode_not_found") {
                return .failure(.targetNotFound)
            }
            return .failure(.stateHubRejected(statusCode: http.statusCode, code: errCode))
        }

        let candidates = [
            payload?.local_path,
            payload?.video_path,
            payload?.cover_path,
            payload?.audio_path,
            payload?.manifest_path,
            payload?.srt_path,
        ]
        .compactMap { $0?.trimmingCharacters(in: .whitespacesAndNewlines) }
        .filter { !$0.isEmpty }

        guard !candidates.isEmpty else {
            return .failure(.targetNotFound)
        }

        let effectiveRoots = allowedRoots ?? resolveAllowedArtifactRoots(
            environment: environment,
            homeDirectoryURL: homeDirectoryURL,
            fileManager: fileManager
        )

        var firstError: MatrixDeepLinkError = .targetNotFound
        for candidate in candidates {
            switch validateCanonicalTargetPath(candidate, allowedRoots: effectiveRoots, fileManager: fileManager) {
            case .success(let resolvedURL):
                return .success(resolvedURL)
            case .failure(let err):
                if err == .outsideAllowedRoots {
                    return .failure(.outsideAllowedRoots)
                }
                firstError = err
            }
        }
        return .failure(firstError)
    }
}
#endif
