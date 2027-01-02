import Darwin
import Foundation

public protocol GatewayHTTPTransport: Sendable {
    func send(_ request: URLRequest) async throws -> (Data, HTTPURLResponse)
}

public struct URLSessionGatewayTransport: GatewayHTTPTransport {
    private let session: URLSession
    public init(session: URLSession = .shared) { self.session = session }
    public func send(_ request: URLRequest) async throws -> (Data, HTTPURLResponse) {
        let (data, response) = try await session.data(for: request)
        guard let http = response as? HTTPURLResponse else {
            throw OPLGatewayControlError(code: "invalid_response", message: "网关返回了非 HTTP 响应")
        }
        return (data, http)
    }
}

public struct OPLGatewayControlError: LocalizedError, Equatable, Sendable {
    public let code: String
    public let message: String
    public let status: Int?
    public init(code: String, message: String, status: Int? = nil) {
        self.code = code; self.message = GatewayRedaction.scrubText(message); self.status = status
    }
    public var errorDescription: String? { message }
}

public enum GatewayLoginOutcome: Equatable, Sendable {
    case authenticated(GatewaySession), twoFactorRequired(tempToken: String)
}

public enum GatewayCoordinatorLoginResult: Sendable {
    case authenticated(GatewayMetadataState), twoFactorRequired(tempToken: String)
}

public struct OPLGatewayControlClient: Sendable {
    public static let defaultControlBaseURL = "https://gateway.medopl.com/api/v1"
    public static let defaultInferenceOrigin = "https://gateway.medopl.com"
    private static let maxResponseBytes = 1_048_576
    public let controlBaseURL: String
    public let inferenceOrigin: String
    public let transport: GatewayHTTPTransport
    public let requestTimeout: TimeInterval

    public init(
        controlBaseURL: String = Self.defaultControlBaseURL,
        inferenceOrigin: String? = nil,
        transport: GatewayHTTPTransport = URLSessionGatewayTransport(),
        requestTimeout: TimeInterval = 15
    ) {
        let trimmed = controlBaseURL.trimmingCharacters(in: .whitespacesAndNewlines).replacingOccurrences(of: #"/+$"#, with: "", options: .regularExpression)
        self.controlBaseURL = trimmed
        let explicit = inferenceOrigin?.trimmingCharacters(in: .whitespacesAndNewlines).replacingOccurrences(of: #"/+$"#, with: "", options: .regularExpression)
        self.inferenceOrigin = (explicit?.isEmpty == false) ? explicit! : (trimmed.hasSuffix("/api/v1") ? String(trimmed.dropLast("/api/v1".count)) : Self.defaultInferenceOrigin)
        self.transport = transport; self.requestTimeout = requestTimeout
    }

    private static func extractSession(from root: [String: JSONValue], missingMessage: String, missingCode: String = "session_unavailable") throws -> GatewaySession {
        let access = root["access_token"]?.stringValue ?? root["accessToken"]?.stringValue ?? root["token"]?.stringValue
        let refresh = root["refresh_token"]?.stringValue ?? root["refreshToken"]?.stringValue
        guard let access, let refresh else { throw OPLGatewayControlError(code: missingCode, message: missingMessage) }
        return GatewaySession(accessToken: access, refreshToken: refresh)
    }

    private static func groupIDField(_ groupId: String?) -> JSONValue? {
        guard let groupId, !groupId.isEmpty else { return nil }
        return Int64(groupId).flatMap { $0 > 0 ? .int($0) : nil } ?? .string(groupId)
    }

    public func publicSettings() async throws -> (turnstile: Bool, totp: Bool) {
        let r = try await requestRecord(path: "/settings/public")
        return (r["turnstile_enabled"]?.boolValue == true || r["turnstileEnabled"]?.boolValue == true,
                r["totp_enabled"]?.boolValue == true || r["totpEnabled"]?.boolValue == true || r["require_totp"]?.boolValue == true)
    }

    public func loginChallenge(email: String, password: String) async throws -> GatewayLoginOutcome {
        let clean = email.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !clean.isEmpty, !password.isEmpty else { throw OPLGatewayControlError(code: "invalid_credentials", message: "请输入 OPL Cloud 账号邮箱与密码") }
        let root = try await requestRecord(path: "/auth/login", method: "POST", body: ["email": .string(clean), "password": .string(password)])
        let temp = (root["temp_token"]?.stringValue ?? root["tempToken"]?.stringValue)?.trimmingCharacters(in: .whitespacesAndNewlines)
        if root["requires_2fa"]?.boolValue == true || (temp?.isEmpty == false) {
            guard let temp, !temp.isEmpty else { throw OPLGatewayControlError(code: "challenge_required", message: "该账号启用了两步验证，但服务端未返回验证挑战令牌") }
            return .twoFactorRequired(tempToken: temp)
        }
        return .authenticated(try Self.extractSession(from: root, missingMessage: "OPL Cloud 未返回有效的登录会话令牌"))
    }

    public func login(email: String, password: String) async throws -> GatewaySession {
        if case .authenticated(let s) = try await loginChallenge(email: email, password: password) { return s }
        throw OPLGatewayControlError(code: "challenge_required", message: "该账户启用了二次验证，请输入两步验证码完成登录")
    }

    public func verifyTwoFactor(tempToken: String, totpCode: String) async throws -> GatewaySession {
        let t = tempToken.trimmingCharacters(in: .whitespacesAndNewlines), c = totpCode.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !t.isEmpty, !c.isEmpty else { throw OPLGatewayControlError(code: "invalid_credentials", message: "请输入有效的 6 位两步验证码") }
        let root = try await requestRecord(path: "/auth/login/2fa", method: "POST", body: ["temp_token": .string(t), "totp_code": .string(c)])
        return try Self.extractSession(from: root, missingMessage: "两步验证未返回有效的登录会话令牌")
    }

    public func refreshSession(refreshToken: String) async throws -> GatewaySession {
        let r = refreshToken.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !r.isEmpty else { throw OPLGatewayControlError(code: "reauth_required", message: "缺少可用于续期的会话令牌") }
        let root = try await requestRecord(path: "/auth/refresh", method: "POST", body: ["refresh_token": .string(r)])
        return try Self.extractSession(from: root, missingMessage: "已保存的 OPL Cloud 会话已过期，请重新登录", missingCode: "reauth_required")
    }

    public func logout(accessToken: String?) async {
        guard let token = accessToken, !token.isEmpty else { return }
        _ = try? await sendControlRequest(path: "/auth/logout", method: "POST", accessToken: token, body: [:])
    }

    public func profile(accessToken: String) async throws -> GatewayProfile {
        let root = try await requestRecord(path: "/user/profile", accessToken: accessToken)
        let u = root["user"]?.objectValue ?? root
        return GatewayProfile(
            userId: u["id"]?.identifierValue ?? u["user_id"]?.identifierValue ?? u["userId"]?.identifierValue,
            displayName: u["username"]?.stringValue ?? u["name"]?.stringValue ?? u["display_name"]?.stringValue,
            email: u["email"]?.stringValue, status: u["status"]?.stringValue ?? "active",
            balanceAmount: u["balance"]?.doubleValue ?? u["balance_amount"]?.doubleValue ?? root["balance"]?.doubleValue,
            balanceCurrency: u["currency"]?.stringValue ?? root["currency"]?.stringValue ?? "USD"
        )
    }

    public func usage(accessToken: String) async throws -> GatewayUsage {
        let r = try await requestRecord(path: "/usage/dashboard/stats", accessToken: accessToken)
        let todayTokens = r["today_tokens"]?.int64Value ?? r["todayTokens"]?.int64Value
        let totalTokens = r["total_tokens"]?.int64Value ?? r["totalTokens"]?.int64Value
        let todayCost = r["today_actual_cost"]?.doubleValue ?? r["todayCost"]?.doubleValue
        let totalCost = r["total_actual_cost"]?.doubleValue ?? r["totalCost"]?.doubleValue
        let currency = r["currency"]?.stringValue ?? "USD"
        return GatewayUsage(
            todayTokens: todayTokens,
            totalTokens: totalTokens,
            todayCost: todayCost,
            totalCost: totalCost,
            currency: currency
        )
    }

    public func availableGroups(accessToken: String) async throws -> [GatewayAvailableGroup] {
        let payload = try await sendControlRequest(path: "/groups/available", accessToken: accessToken)
        return Self.extractList(from: payload, fields: ["groups", "items"]).compactMap { entry in
            guard let o = entry.objectValue, let id = o["id"]?.identifierValue ?? o["group_id"]?.identifierValue ?? o["groupId"]?.identifierValue else { return nil }
            let label = o["name"]?.stringValue ?? o["label"]?.stringValue ?? id
            return GatewayAvailableGroup(id: id, slug: GatewayGroupCatalog.descriptor(forSlugOrLabel: label).slug, label: label, rateMultiplier: o["rate_multiplier"]?.doubleValue ?? o["rateMultiplier"]?.doubleValue, raw: o)
        }
    }

    public func listKeys(accessToken: String, search: String = "") async throws -> [GatewayManagedKey] {
        let q = search.addingPercentEncoding(withAllowedCharacters: .urlQueryAllowed) ?? ""
        let payload = try await sendControlRequest(path: "/keys?search=\(q)&page_size=100", accessToken: accessToken)
        return Self.extractList(from: payload, fields: ["keys", "items"]).compactMap { $0.objectValue.flatMap { Self.normalizeKey($0["key"]?.objectValue ?? $0) } }
    }

    public func createKey(accessToken: String, name: String, groupId: String?) async throws -> GatewayManagedKey {
        var body: [String: JSONValue] = ["name": .string(name)]
        if let g = Self.groupIDField(groupId) { body["group_id"] = g }
        let root = try await requestRecord(path: "/keys", method: "POST", accessToken: accessToken, body: body)
        guard let k = Self.normalizeKey(root["key"]?.objectValue ?? root) else { throw OPLGatewayControlError(code: "key_unavailable", message: "OPL Gateway 已响应创建请求但未返回可用分组密钥") }
        return k
    }

    public func updateKey(accessToken: String, key: GatewayManagedKey, name: String? = nil, status: String? = nil) async throws -> GatewayManagedKey? {
        var body = key.raw
        body["name"] = .string(name ?? key.name); body["status"] = .string(status ?? key.status)
        if let g = Self.groupIDField(key.groupId) { body["group_id"] = g }
        let id = key.id.addingPercentEncoding(withAllowedCharacters: .urlPathAllowed) ?? key.id
        let payload = try await sendControlRequest(path: "/keys/\(id)", method: "PUT", accessToken: accessToken, body: body)
        return Self.unwrapEnvelope(payload).objectValue.flatMap { Self.normalizeKey($0["key"]?.objectValue ?? $0) }
    }

    public func discoverModels(forGroupSlug groupSlug: String, apiKey: String) async throws -> (models: [String], endpoint: String) {
        let cleanKey = apiKey.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !cleanKey.isEmpty else { throw OPLGatewayControlError(code: "missing_credentials", message: "分组 \(groupSlug) 尚未配置独立 API Key") }
        let desc = GatewayGroupCatalog.descriptor(forSlugOrLabel: groupSlug)
        let endpoint = "\(inferenceOrigin)\(desc.discoveryKind == .geminiNative ? "/v1beta/models" : "/v1/models")"
        guard let url = URL(string: endpoint) else { throw OPLGatewayControlError(code: "invalid_endpoint", message: "无效的模型探测地址：\(endpoint)") }
        var req = URLRequest(url: url); req.timeoutInterval = requestTimeout
        req.setValue("application/json", forHTTPHeaderField: "Accept")
        req.setValue("Bearer \(cleanKey)", forHTTPHeaderField: "Authorization")
        if desc.discoveryKind == .geminiNative { req.setValue(cleanKey, forHTTPHeaderField: "x-goog-api-key") }
        let (data, resp): (Data, HTTPURLResponse)
        do { (data, resp) = try await transport.send(req) }
        catch let e as OPLGatewayControlError { throw e }
        catch { throw OPLGatewayControlError(code: "network_unreachable", message: "无法连接 OPL Gateway 模型探测端点（\(error.localizedDescription)）") }
        guard (200...299).contains(resp.statusCode) else {
            throw OPLGatewayControlError(code: Self.failureCode(forStatus: resp.statusCode), message: "分组 \(desc.displayName) 模型探测失败（HTTP \(resp.statusCode)）", status: resp.statusCode)
        }
        guard data.count <= Self.maxResponseBytes else { throw OPLGatewayControlError(code: "response_too_large", message: "模型列表响应体积超出限制") }
        guard !data.isEmpty else { return ([], endpoint) }
        guard let parsed = try? JSONDecoder().decode(JSONValue.self, from: data) else { throw OPLGatewayControlError(code: "response_invalid", message: "模型探测端点返回了无效 JSON") }
        return (Self.parseDiscoveredModelIDs(from: parsed, discoveryKind: desc.discoveryKind), endpoint)
    }

    public static func parseDiscoveredModelIDs(from rootValue: JSONValue, discoveryKind: GatewayModelDiscoveryKind) -> [String] {
        let unwrapped = unwrapEnvelope(rootValue)
        var seen = Set<String>(), ordered: [String] = []
        let append: (String?) -> Void = { raw in
            guard var c = raw?.trimmingCharacters(in: .whitespacesAndNewlines), !c.isEmpty else { return }
            if c.hasPrefix("models/") { c = String(c.dropFirst(7)) }
            if !c.isEmpty && seen.insert(c).inserted { ordered.append(c) }
        }
        let consumeList: ([JSONValue]) -> Void = { list in
            for item in list {
                if let s = item.stringValue { append(s) }
                else if let o = item.objectValue { append(discoveryKind == .geminiNative ? (o["name"]?.stringValue ?? o["id"]?.stringValue) : (o["id"]?.stringValue ?? o["name"]?.stringValue)) }
            }
        }
        if let arr = unwrapped.arrayValue { consumeList(arr); return ordered }
        if let obj = unwrapped.objectValue {
            for field in (discoveryKind == .geminiNative ? ["models", "data", "items"] : ["data", "models", "items"]) {
                if let list = obj[field]?.arrayValue { consumeList(list); if !ordered.isEmpty { return ordered } }
            }
        }
        return ordered
    }

    private func requestRecord(path: String, method: String = "GET", accessToken: String? = nil, body: [String: JSONValue]? = nil) async throws -> [String: JSONValue] {
        Self.unwrapEnvelope(try await sendControlRequest(path: path, method: method, accessToken: accessToken, body: body)).objectValue ?? [:]
    }

    private func sendControlRequest(path: String, method: String = "GET", accessToken: String? = nil, body: [String: JSONValue]? = nil) async throws -> JSONValue {
        let normalized = path.hasPrefix("/") ? path : "/\(path)"
        guard let url = URL(string: "\(controlBaseURL)\(normalized)") else { throw OPLGatewayControlError(code: "invalid_endpoint", message: "无效的 OPL Gateway 控制面地址") }
        let maxAttempts = method == "GET" ? 2 : 1
        var lastError: Error?
        for attempt in 0..<maxAttempts {
            var req = URLRequest(url: url); req.httpMethod = method; req.timeoutInterval = requestTimeout
            req.setValue("application/json", forHTTPHeaderField: "Accept")
            if let accessToken, !accessToken.isEmpty { req.setValue("Bearer \(accessToken)", forHTTPHeaderField: "Authorization") }
            if let body { req.setValue("application/json", forHTTPHeaderField: "Content-Type"); req.httpBody = try JSONEncoder().encode(JSONValue.object(body)) }
            do {
                let (data, resp) = try await transport.send(req)
                guard (200...299).contains(resp.statusCode) else {
                    let code = Self.failureCode(forStatus: resp.statusCode)
                    throw OPLGatewayControlError(code: code, message: Self.rejectionMessage(forCode: code, status: resp.statusCode), status: resp.statusCode)
                }
                guard data.count <= Self.maxResponseBytes else { throw OPLGatewayControlError(code: "response_too_large", message: "OPL Gateway 返回响应过大") }
                if data.isEmpty { return .object([:]) }
                guard let parsed = try? JSONDecoder().decode(JSONValue.self, from: data) else { throw OPLGatewayControlError(code: "response_invalid", message: "OPL Gateway 返回了无法解析的响应") }
                if let envCode = parsed.objectValue?["code"] {
                    let ok: Bool = switch envCode { case .int(0), .int(200): true; case .string(let s): ["0", "200", "success"].contains(s.lowercased()); default: false }
                    if !ok { throw OPLGatewayControlError(code: "request_rejected", message: parsed.objectValue?["message"]?.stringValue ?? "OPL Gateway 拒绝了该请求") }
                }
                return parsed
            } catch let e as OPLGatewayControlError {
                lastError = e
                let retryable = e.status.map { $0 >= 500 || $0 == 429 } ?? false
                if !retryable || attempt + 1 >= maxAttempts { throw e }
            } catch {
                lastError = error
                if attempt + 1 >= maxAttempts { break }
            }
        }
        if let e = lastError as? OPLGatewayControlError { throw e }
        let isTimeout = (lastError as NSError?)?.domain == NSURLErrorDomain && (lastError as NSError?)?.code == NSURLErrorTimedOut
        throw OPLGatewayControlError(code: isTimeout ? "network_timeout" : "network_unreachable", message: isTimeout ? "连接 OPL Gateway 超时" : "无法连接 OPL Gateway")
    }

    private static func unwrapEnvelope(_ v: JSONValue) -> JSONValue {
        guard let o = v.objectValue else { return v }
        if let d = o["data"], d != .null { return d }
        if let r = o["result"], r != .null { return r }
        return v
    }

    private static func extractList(from v: JSONValue, fields: [String]) -> [JSONValue] {
        let inner = unwrapEnvelope(v)
        if let arr = inner.arrayValue { return arr }
        if let obj = inner.objectValue { for f in fields { if let arr = obj[f]?.arrayValue { return arr } } }
        return []
    }

    private static func normalizeKey(_ obj: [String: JSONValue]) -> GatewayManagedKey? {
        guard let id = obj["id"]?.identifierValue ?? obj["key_id"]?.identifierValue ?? obj["keyId"]?.identifierValue,
              let name = obj["name"]?.stringValue,
              let key = obj["key"]?.stringValue ?? obj["api_key"]?.stringValue ?? obj["apiKey"]?.stringValue else { return nil }
        return GatewayManagedKey(id: id, name: name, key: key, status: obj["status"]?.stringValue ?? "active", groupId: obj["group_id"]?.identifierValue ?? obj["groupId"]?.identifierValue, raw: obj)
    }

    private static func failureCode(forStatus s: Int) -> String {
        switch s { case 401: "invalid_credentials"; case 403: "account_disabled"; case 409: "gateway_conflict"; case 422: "request_rejected"; case 429: "rate_limited"; case 500...599: "gateway_unavailable"; default: "request_failed" }
    }

    private static func rejectionMessage(forCode code: String, status: Int) -> String {
        switch code {
        case "invalid_credentials": "账户邮箱、密码或认证令牌无效（HTTP 401）"
        case "account_disabled": "当前账户或分组权限已被禁用（HTTP 403）"
        case "rate_limited": "请求过于频繁，请稍后重试（HTTP 429）"
        case "gateway_unavailable": "OPL Gateway 服务暂时不可用（HTTP \(status)）"
        default: "OPL Gateway 拒绝了请求（HTTP \(status)）"
        }
    }
}

public final class OPLGatewayCoordinator: @unchecked Sendable {
    public let secretStore: GatewaySecretStore
    public let metadataStore: GatewayMetadataStore
    public let transport: GatewayHTTPTransport
    public let homeDirectory: URL
    public let environment: [String: String]

    public init(
        secretStore: GatewaySecretStore = FileBackedGatewaySecretStore.defaultStore(),
        metadataStore: GatewayMetadataStore = GatewayMetadataStore(),
        transport: GatewayHTTPTransport = URLSessionGatewayTransport(),
        homeDirectory: URL = AgentEnvironmentPaths.resolvedHomeDirectory(),
        environment: [String: String] = ProcessInfo.processInfo.environment
    ) {
        self.secretStore = secretStore; self.metadataStore = metadataStore; self.transport = transport
        self.homeDirectory = homeDirectory; self.environment = environment
    }

    public func currentState() -> GatewayMetadataState { metadataStore.load() }
    public func isSignedIn() -> Bool { secretStore.hasSession() }
    public func makeClient(for state: GatewayMetadataState? = nil) -> OPLGatewayControlClient {
        let s = state ?? metadataStore.load()
        return OPLGatewayControlClient(controlBaseURL: s.controlBaseURL, inferenceOrigin: s.inferenceOrigin, transport: transport)
    }

    public static func localOPLCredentialsLocations(homeDirectory: URL = AgentEnvironmentPaths.resolvedHomeDirectory(), environment: [String: String] = ProcessInfo.processInfo.environment) -> [URL] {
        var cands: [URL] = []
        if let h = environment["OPL_HOME"]?.trimmingCharacters(in: .whitespacesAndNewlines), !h.isEmpty {
            cands.append(URL(fileURLWithPath: (h as NSString).expandingTildeInPath, isDirectory: true).appendingPathComponent("gateway/credentials.json"))
        }
        cands += [homeDirectory.appendingPathComponent("Library/Application Support/OPL/opl/gateway/credentials.json"), homeDirectory.appendingPathComponent(".opl/gateway/credentials.json")]
        var seen = Set<String>()
        return cands.filter { seen.insert($0.standardizedFileURL.path).inserted }
    }

    public static func hasReusableLocalOPLSession(homeDirectory: URL = AgentEnvironmentPaths.resolvedHomeDirectory(), environment: [String: String] = ProcessInfo.processInfo.environment) -> Bool {
        localOPLCredentialsLocations(homeDirectory: homeDirectory, environment: environment).contains { readLocalCredentialsRecord(at: $0) != nil }
    }

    public func hasReusableLocalOPLSession() -> Bool { Self.hasReusableLocalOPLSession(homeDirectory: homeDirectory, environment: environment) }

    private static func readLocalCredentialsRecord(at url: URL) -> (raw: [String: Any], refreshToken: String)? {
        var st = stat()
        guard lstat(url.path, &st) == 0, (st.st_mode & S_IFMT) == S_IFREG,
              let data = try? Data(contentsOf: url),
              let obj = (try? JSONSerialization.jsonObject(with: data)) as? [String: Any] else { return nil }
        let refresh = ((obj["refresh_token"] as? String) ?? (obj["refreshToken"] as? String))?.trimmingCharacters(in: .whitespacesAndNewlines) ?? ""
        return refresh.isEmpty ? nil : (obj, refresh)
    }

    private static func writeLocalCredentialsRecord(_ raw: [String: Any], updatedRefreshToken: String, to url: URL) throws {
        var next = raw; next["refresh_token"] = updatedRefreshToken
        next["surface_kind"] = next["surface_kind"] ?? "opl_gateway_credentials.v1"
        let dir = url.deletingLastPathComponent()
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true, attributes: [.posixPermissions: 0o700])
        let data = try JSONSerialization.data(withJSONObject: next, options: [.prettyPrinted, .sortedKeys, .withoutEscapingSlashes]) + Data([0x0A])
        let tmp = dir.appendingPathComponent(".\(url.lastPathComponent).tmp.\(UUID().uuidString)")
        guard FileManager.default.createFile(atPath: tmp.path, contents: data, attributes: [.posixPermissions: 0o600]) else {
            throw OPLGatewayControlError(code: "io_failure", message: "无法更新本机 OPL 凭据文件")
        }
        guard Darwin.rename(tmp.path, url.path) == 0 else {
            try? FileManager.default.removeItem(at: tmp)
            throw OPLGatewayControlError(code: "io_failure", message: "无法原子替换本机 OPL 凭据文件")
        }
        try? FileManager.default.setAttributes([.posixPermissions: 0o600], ofItemAtPath: url.path)
    }

    private static func withLocalOPLAccountLock<T>(directory: URL, body: () async throws -> T) async throws -> T {
        let fm = FileManager.default
        try fm.createDirectory(at: directory, withIntermediateDirectories: true, attributes: [.posixPermissions: 0o700])
        let lockURL = directory.appendingPathComponent("account.lock"), deadline = Date().addingTimeInterval(3.5)
        var acquired = false
        while Date() < deadline {
            let fd = Darwin.open(lockURL.path, O_CREAT | O_EXCL | O_WRONLY, 0o600)
            if fd >= 0 {
                let p = Array("\(getpid())\n".utf8); _ = p.withUnsafeBytes { Darwin.write(fd, $0.baseAddress, $0.count) }
                Darwin.close(fd); acquired = true; break
            }
            if errno == EEXIST {
                if let text = try? String(contentsOf: lockURL, encoding: .utf8), let pid = Int32(text.trimmingCharacters(in: .whitespacesAndNewlines)), pid > 0, Darwin.kill(pid, 0) != 0, errno == ESRCH {
                    try? fm.removeItem(at: lockURL); continue
                }
                try? await Task.sleep(nanoseconds: 60_000_000); continue
            }
            break
        }
        guard acquired else { throw OPLGatewayControlError(code: "gateway_conflict", message: "本机 OPL 账号会话正在更新，请稍后重试") }
        defer { try? fm.removeItem(at: lockURL) }
        return try await body()
    }

    private func applyCustomURL(_ state: inout GatewayMetadataState, _ customURL: String?) {
        guard let c = customURL?.trimmingCharacters(in: .whitespacesAndNewlines), !c.isEmpty else { return }
        let tmp = OPLGatewayControlClient(controlBaseURL: c, transport: transport)
        state.controlBaseURL = tmp.controlBaseURL; state.inferenceOrigin = tmp.inferenceOrigin
    }

    public func beginLogin(email: String, password: String, controlBaseURL: String? = nil, claimAllGroups: Bool = true, probeModelsAfterLogin: Bool = true) async throws -> GatewayCoordinatorLoginResult {
        var state = metadataStore.load(); applyCustomURL(&state, controlBaseURL); try? metadataStore.save(state)
        switch try await makeClient(for: state).loginChallenge(email: email, password: password) {
        case .twoFactorRequired(let temp): return .twoFactorRequired(tempToken: temp)
        case .authenticated(let session):
            return .authenticated(try await completeAuthenticatedSession(session, fallbackEmail: email, sourceLabel: "OPL Cloud 登录", state: state, claimAllGroups: claimAllGroups, probeModelsAfterLogin: probeModelsAfterLogin))
        }
    }

    @discardableResult
    public func verifyTwoFactorLogin(tempToken: String, totpCode: String, claimAllGroups: Bool = true, probeModelsAfterLogin: Bool = true) async throws -> GatewayMetadataState {
        let state = metadataStore.load()
        let session = try await makeClient(for: state).verifyTwoFactor(tempToken: tempToken, totpCode: totpCode)
        return try await completeAuthenticatedSession(session, fallbackEmail: nil, sourceLabel: "OPL Cloud 两步验证登录", state: state, claimAllGroups: claimAllGroups, probeModelsAfterLogin: probeModelsAfterLogin)
    }

    @discardableResult
    public func importSession(accessToken: String, refreshToken: String, controlBaseURL: String? = nil, claimAllGroups: Bool = true, probeModelsAfterLogin: Bool = true) async throws -> GatewayMetadataState {
        let a = accessToken.trimmingCharacters(in: .whitespacesAndNewlines), r = refreshToken.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !r.isEmpty else { throw OPLGatewayControlError(code: "session_unavailable", message: "缺少可同步的 OPL Cloud 会话令牌") }
        var state = metadataStore.load(); applyCustomURL(&state, controlBaseURL)
        let session = a.isEmpty ? try await makeClient(for: state).refreshSession(refreshToken: r) : GatewaySession(accessToken: a, refreshToken: r)
        return try await completeAuthenticatedSession(session, fallbackEmail: nil, sourceLabel: "OPL Cloud 单点登录同步", state: state, claimAllGroups: claimAllGroups, probeModelsAfterLogin: probeModelsAfterLogin)
    }

    @discardableResult
    public func reuseLocalOPLSession(claimAllGroups: Bool = true, probeModelsAfterLogin: Bool = true) async throws -> GatewayMetadataState {
        guard let targetURL = Self.localOPLCredentialsLocations(homeDirectory: homeDirectory, environment: environment).first(where: { Self.readLocalCredentialsRecord(at: $0) != nil }) else {
            throw OPLGatewayControlError(code: "reauth_required", message: "未检测到本机已登录的 OPL Cloud 账号，请先在 One Person Lab 登录或使用邮箱密码登录")
        }
        let state = metadataStore.load(), client = makeClient(for: state)
        let renewed = try await Self.withLocalOPLAccountLock(directory: targetURL.deletingLastPathComponent()) {
            guard let latest = Self.readLocalCredentialsRecord(at: targetURL) else { throw OPLGatewayControlError(code: "reauth_required", message: "本机 OPL Cloud 会话已失效，请重新登录") }
            let next = try await client.refreshSession(refreshToken: latest.refreshToken)
            try Self.writeLocalCredentialsRecord(latest.raw, updatedRefreshToken: next.refreshToken, to: targetURL)
            return next
        }
        return try await completeAuthenticatedSession(renewed, fallbackEmail: nil, sourceLabel: "复用本机 OPL Cloud 账号", state: state, claimAllGroups: claimAllGroups, probeModelsAfterLogin: probeModelsAfterLogin)
    }

    @discardableResult
    public func login(email: String, password: String, controlBaseURL: String? = nil, claimAllGroups: Bool = true, probeModelsAfterLogin: Bool = true) async throws -> GatewayMetadataState {
        var state = metadataStore.load(); applyCustomURL(&state, controlBaseURL)
        let session = try await makeClient(for: state).login(email: email, password: password)
        return try await completeAuthenticatedSession(session, fallbackEmail: email, sourceLabel: "OPL Gateway 登录", state: state, claimAllGroups: claimAllGroups, probeModelsAfterLogin: probeModelsAfterLogin)
    }

    private func completeAuthenticatedSession(_ session: GatewaySession, fallbackEmail: String?, sourceLabel: String, state initialState: GatewayMetadataState, claimAllGroups: Bool, probeModelsAfterLogin: Bool) async throws -> GatewayMetadataState {
        var state = initialState
        let client = makeClient(for: state)
        try secretStore.writeSession(session)
        let profile = try await client.profile(accessToken: session.accessToken)
        let usage = try? await client.usage(accessToken: session.accessToken)
        let groups = try await client.availableGroups(accessToken: session.accessToken)
        state.account = GatewayAccountSummary(profile: profile, usage: usage); state.availableGroups = groups
        state.appendLog(category: "gateway.auth", message: "已通过\(sourceLabel)连接账户 \(profile.email ?? fallbackEmail ?? "OPL User")，开放分组数：\(groups.count)")
        try metadataStore.save(state)
        if claimAllGroups { state = try await claimOrCreateAllAuthorizedGroupKeys() }
        if probeModelsAfterLogin { state = (await probeAllConfiguredGroups(recordDiffBanner: false)).state }
        return state
    }

    @discardableResult
    public func logout(clearGroupKeysFromVault: Bool = false) async throws -> GatewayMetadataState {
        var state = metadataStore.load()
        await makeClient(for: state).logout(accessToken: (try? secretStore.readSession())?.accessToken)
        try secretStore.clearSession()
        if clearGroupKeysFromVault { for slug in state.managedGroupKeys.keys { try? secretStore.deleteGroupKey(slug) }; state.managedGroupKeys.removeAll() }
        state.account = nil; state.appendLog(category: "gateway.auth", message: "已注销 OPL Gateway 会话")
        try metadataStore.save(state); return state
    }

    @discardableResult
    public func refreshAccountAndGroups() async throws -> GatewayMetadataState {
        var state = metadataStore.load()
        do {
            let (p, u, g) = try await withAuthenticatedClient(state: state) { client, token in
                (try await client.profile(accessToken: token), try? await client.usage(accessToken: token), try await client.availableGroups(accessToken: token))
            }
            state = metadataStore.load(); state.account = GatewayAccountSummary(profile: p, usage: u); state.availableGroups = g
            state.appendLog(category: "gateway.refresh", message: "已刷新账户概览与 \(g.count) 个分组状态")
            try metadataStore.save(state); return state
        } catch let e as OPLGatewayControlError where e.code == "reauth_required" {
            state = metadataStore.load(); state.appendLog(category: "gateway.refresh", level: "warning", message: e.message); try? metadataStore.save(state); throw e
        } catch {
            state = metadataStore.load(); state.appendLog(category: "gateway.refresh", level: "warning", message: "刷新账户失败（保留本地缓存）：\(error.localizedDescription)"); try? metadataStore.save(state); throw error
        }
    }

    @discardableResult
    public func claimOrCreateGroupKey(groupSlug: String, adoptExistingInGroup: Bool = true, forceCreateNew: Bool = false) async throws -> (metadata: GatewayManagedKeyMetadata, created: Bool) {
        var state = metadataStore.load()
        if state.availableGroups.isEmpty { state = try await refreshAccountAndGroups() }
        let targetSlug = GatewayGroupCatalog.descriptor(forSlugOrLabel: groupSlug).slug
        guard let group = state.availableGroups.first(where: { $0.slug == targetSlug || $0.id == groupSlug }) else {
            throw OPLGatewayControlError(code: "group_selection_required", message: "当前 OPL Gateway 账户未授权分组 \(groupSlug)")
        }
        let desc = GatewayGroupCatalog.descriptor(forSlugOrLabel: group.label), host = state.hostIdentifier
        let canonical = GatewayHostIdentity.canonicalKeyName(groupKeyLabel: desc.keyLabel, hostLabel: host)
        let (key, created) = try await withAuthenticatedClient(state: state) { client, token -> (GatewayManagedKey, Bool) in
            if !forceCreateNew {
                let active = (try await client.listKeys(accessToken: token)).filter { $0.groupId == group.id && $0.status.lowercased() == "active" }
                if let match = active.first(where: { GatewayHostIdentity.matchesHostKeyName($0.name, groupKeyLabel: desc.keyLabel, hostLabel: host) }) { return (match, false) }
                if adoptExistingInGroup, let adoptable = active.first(where: \.isEligibleForGroupAdoption) { return (adoptable, false) }
            }
            return (try await client.createKey(accessToken: token, name: canonical, groupId: group.id), true)
        }
        try secretStore.writeGroupKey(key.key, for: group.slug)
        var latest = metadataStore.load()
        let meta = key.toMetadata(groupSlug: group.slug)
        latest.managedGroupKeys[group.slug] = meta
        latest.appendLog(category: "gateway.keys", message: "\(created ? "已新建" : "已认领")分组 \(desc.displayName) 密钥 \(meta.maskedKey)（\(meta.name)）")
        try metadataStore.save(latest); return (meta, created)
    }

    @discardableResult
    public func claimOrCreateAllAuthorizedGroupKeys(adoptExistingInGroup: Bool = true) async throws -> GatewayMetadataState {
        var state = metadataStore.load()
        if state.availableGroups.isEmpty { state = try await refreshAccountAndGroups() }
        for group in state.availableGroups {
            do { _ = try await claimOrCreateGroupKey(groupSlug: group.slug, adoptExistingInGroup: adoptExistingInGroup) }
            catch { var l = metadataStore.load(); l.appendLog(category: "gateway.keys", level: "warning", message: "分组 \(group.label) 密钥同步跳过：\(error.localizedDescription)"); try? metadataStore.save(l) }
        }
        return metadataStore.load()
    }

    public func updateGroupKeyStatus(groupSlug: String, newStatus: String, newName: String? = nil) async throws {
        let state = metadataStore.load(), slug = GatewayGroupCatalog.descriptor(forSlugOrLabel: groupSlug).slug
        try await withAuthenticatedClient(state: state) { client, token in
            let keys = try await client.listKeys(accessToken: token)
            guard let meta = state.managedGroupKeys[slug], let target = keys.first(where: { $0.id == meta.keyId }) else {
                throw OPLGatewayControlError(code: "key_unavailable", message: "未在 OPL Gateway 找到分组 \(slug) 的受管密钥记录")
            }
            _ = try await client.updateKey(accessToken: token, key: target, name: newName, status: newStatus)
        }
        var updated = metadataStore.load()
        if var meta = updated.managedGroupKeys[slug] {
            meta.status = newStatus; if let newName { meta.name = newName }; meta.updatedAt = Date()
            updated.managedGroupKeys[slug] = meta
        }
        updated.appendLog(category: "gateway.keys", message: "已更新分组 \(slug) 密钥状态为 \(newStatus)")
        try metadataStore.save(updated)
    }

    @discardableResult
    public func probeGroupModels(groupSlug: String, recordDiffBanner: Bool = true) async -> (cache: GatewayGroupModelCache?, diff: GatewayModelWhitelistDiff?, error: String?) {
        let desc = GatewayGroupCatalog.descriptor(forSlugOrLabel: groupSlug), slug = desc.slug
        var state = metadataStore.load(); let prev = state.modelCache[slug]?.modelIDs
        guard let apiKey = try? secretStore.readGroupKey(slug), !apiKey.isEmpty else {
            return (state.modelCache[slug], nil, "分组 \(desc.displayName) 尚未在钥匙串中保存 API Key")
        }
        do {
            let (discovered, endpoint) = try await makeClient(for: state).discoverModels(forGroupSlug: slug, apiKey: apiKey)
            state = metadataStore.load()
            if discovered.isEmpty, let existing = state.modelCache[slug], !existing.modelIDs.isEmpty {
                var p = existing; p.lastError = "上游返回空模型列表，已保留上次缓存"; state.modelCache[slug] = p; try? metadataStore.save(state)
                return (p, nil, p.lastError)
            }
            let cache = GatewayGroupModelCache(groupSlug: slug, modelIDs: discovered, probedAt: Date(), endpoint: endpoint, lastError: nil)
            state.modelCache[slug] = cache
            var diffResult: GatewayModelWhitelistDiff?
            if let prev, Set(prev) != Set(discovered) {
                let diff = GatewayModelWhitelistDiff(groupSlug: slug, groupDisplayName: desc.displayName, addedModels: discovered.filter { !Set(prev).contains($0) }, removedModels: prev.filter { !Set(discovered).contains($0) }, previousModels: prev, currentModels: discovered, affectedTargets: GatewayGroupCatalog.affectedTargets(forGroupSlug: slug))
                diffResult = diff
                if recordDiffBanner, diff.hasChanges { state.pendingModelChanges.removeAll { $0.groupSlug == slug }; state.pendingModelChanges.append(diff) }
                state.appendLog(category: "gateway.models", message: "检测到分组 \(desc.displayName) 模型白名单变更：\(diff.summaryText)")
            } else {
                state.appendLog(category: "gateway.models", message: "已探测分组 \(desc.displayName) 可用模型（\(discovered.count) 个）：\(discovered.joined(separator: ", "))")
            }
            try? metadataStore.save(state); return (cache, diffResult, nil)
        } catch {
            let scrubbed = GatewayRedaction.scrubText(error.localizedDescription)
            state = metadataStore.load()
            if var existing = state.modelCache[slug] { existing.lastError = scrubbed; state.modelCache[slug] = existing }
            state.appendLog(category: "gateway.models", level: "warning", message: "分组 \(desc.displayName) 模型探测失败（已保留旧缓存）：\(scrubbed)")
            try? metadataStore.save(state); return (state.modelCache[slug], nil, scrubbed)
        }
    }

    @discardableResult
    public func probeAllConfiguredGroups(recordDiffBanner: Bool = true) async -> (state: GatewayMetadataState, diffs: [GatewayModelWhitelistDiff]) {
        let initial = metadataStore.load()
        var slugs = GatewayGroupCatalog.knownGroups.map(\.slug).filter { secretStore.hasGroupKey($0) }
        slugs += initial.availableGroups.map(\.slug).filter { !slugs.contains($0) && secretStore.hasGroupKey($0) }
        var diffs: [GatewayModelWhitelistDiff] = []
        for slug in slugs { if let d = (await probeGroupModels(groupSlug: slug, recordDiffBanner: recordDiffBanner)).diff, d.hasChanges { diffs.append(d) } }
        return (metadataStore.load(), diffs)
    }

    public func clearPendingModelChanges(forGroupSlugs slugs: Set<String>? = nil) throws {
        var state = metadataStore.load()
        if let slugs { state.pendingModelChanges.removeAll { slugs.contains($0.groupSlug) } } else { state.pendingModelChanges.removeAll() }
        try metadataStore.save(state)
    }

    private func withAuthenticatedClient<T>(state: GatewayMetadataState, operation: (OPLGatewayControlClient, String) async throws -> T) async throws -> T {
        let client = makeClient(for: state)
        guard var session = try secretStore.readSession() else { throw OPLGatewayControlError(code: "reauth_required", message: "尚未登录 OPL Cloud，请先登录账号") }
        if session.accessToken.isEmpty { session = try await renewOrClearSession(client: client, refreshToken: session.refreshToken) }
        do { return try await operation(client, session.accessToken) }
        catch let e as OPLGatewayControlError where e.status == 401 {
            return try await operation(client, (try await renewOrClearSession(client: client, refreshToken: session.refreshToken)).accessToken)
        }
    }

    private func renewOrClearSession(client: OPLGatewayControlClient, refreshToken: String) async throws -> GatewaySession {
        let candidates = Self.localOPLCredentialsLocations(homeDirectory: homeDirectory, environment: environment)
        let rotateAt: (URL, Bool) async throws -> GatewaySession = { url, adoptLatest in
            try await Self.withLocalOPLAccountLock(directory: url.deletingLastPathComponent()) {
                let latest = Self.readLocalCredentialsRecord(at: url)
                if adoptLatest && latest == nil { throw OPLGatewayControlError(code: "reauth_required", message: "本机 OPL Cloud 会话已失效，请重新登录") }
                let renewed = try await client.refreshSession(refreshToken: latest?.refreshToken ?? refreshToken)
                if let latest { try Self.writeLocalCredentialsRecord(latest.raw, updatedRefreshToken: renewed.refreshToken, to: url) }
                try self.secretStore.writeSession(renewed); return renewed
            }
        }
        do {
            if let matched = candidates.first(where: { Self.readLocalCredentialsRecord(at: $0)?.refreshToken == refreshToken }) {
                return try await rotateAt(matched, false)
            }
            let renewed = try await client.refreshSession(refreshToken: refreshToken)
            try secretStore.writeSession(renewed); return renewed
        } catch let e as OPLGatewayControlError {
            if (e.status == 401 || ["reauth_required", "invalid_credentials"].contains(e.code)),
               let rotated = candidates.first(where: { guard let rec = Self.readLocalCredentialsRecord(at: $0) else { return false }; return rec.refreshToken != refreshToken }),
               let adopted = try? await rotateAt(rotated, true) {
                return adopted
            }
            if e.status == 401 || e.status == 403 || e.code == "reauth_required" { try? secretStore.clearSession() }
            throw e
        }
    }
}
