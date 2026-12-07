import Foundation

public protocol GatewayHTTPTransport: Sendable {
    func send(_ request: URLRequest) async throws -> (Data, HTTPURLResponse)
}

public struct URLSessionGatewayTransport: GatewayHTTPTransport {
    private let session: URLSession

    public init(session: URLSession = .shared) {
        self.session = session
    }

    public func send(_ request: URLRequest) async throws -> (Data, HTTPURLResponse) {
        let (data, response) = try await session.data(for: request)
        guard let http = response as? HTTPURLResponse else {
            throw OPLGatewayControlError(
                code: "invalid_response",
                message: "网关返回了非 HTTP 响应"
            )
        }
        return (data, http)
    }
}

public struct OPLGatewayControlError: LocalizedError, Equatable, Sendable {
    public let code: String
    public let message: String
    public let status: Int?

    public init(code: String, message: String, status: Int? = nil) {
        self.code = code
        self.message = GatewayRedaction.scrubText(message)
        self.status = status
    }

    public var errorDescription: String? { message }
}

/// Pure `/api/v1` control-plane and `/v1/models` + `/v1beta/models` model-discovery client.
/// Faithfully implements the frozen `app/opl-dsh` control-plane contract with forward-compatible JSON decoding.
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
        let trimmedControl = controlBaseURL.trimmingCharacters(in: .whitespacesAndNewlines)
            .replacingOccurrences(of: #"/+$"#, with: "", options: .regularExpression)
        self.controlBaseURL = trimmedControl
        if let explicitOrigin = inferenceOrigin?.trimmingCharacters(in: .whitespacesAndNewlines),
           !explicitOrigin.isEmpty {
            self.inferenceOrigin = explicitOrigin.replacingOccurrences(
                of: #"/+$"#,
                with: "",
                options: .regularExpression
            )
        } else if trimmedControl.hasSuffix("/api/v1") {
            self.inferenceOrigin = String(trimmedControl.dropLast("/api/v1".count))
        } else {
            self.inferenceOrigin = Self.defaultInferenceOrigin
        }
        self.transport = transport
        self.requestTimeout = requestTimeout
    }

    public func publicSettings() async throws -> (turnstile: Bool, totp: Bool) {
        let root = try await requestRecord(path: "/settings/public")
        let turnstile = root["turnstile_enabled"]?.boolValue == true
            || root["turnstileEnabled"]?.boolValue == true
        let totp = root["totp_enabled"]?.boolValue == true
            || root["totpEnabled"]?.boolValue == true
            || root["require_totp"]?.boolValue == true
        return (turnstile, totp)
    }

    public func login(email: String, password: String) async throws -> GatewaySession {
        let cleanEmail = email.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !cleanEmail.isEmpty, !password.isEmpty else {
            throw OPLGatewayControlError(
                code: "invalid_credentials",
                message: "请输入 OPL Gateway 账户邮箱与密码"
            )
        }
        let body: [String: JSONValue] = [
            "email": .string(cleanEmail),
            "password": .string(password)
        ]
        let root = try await requestRecord(path: "/auth/login", method: "POST", body: body)
        if root["requires_2fa"]?.boolValue == true
            || root["temp_token"]?.stringValue != nil
            || root["tempToken"]?.stringValue != nil {
            throw OPLGatewayControlError(
                code: "challenge_required",
                message: "该账户启用了二次验证，暂不支持无交互登录"
            )
        }
        let access = root["access_token"]?.stringValue
            ?? root["accessToken"]?.stringValue
            ?? root["token"]?.stringValue
        let refresh = root["refresh_token"]?.stringValue
            ?? root["refreshToken"]?.stringValue
        guard let access, let refresh else {
            throw OPLGatewayControlError(
                code: "session_unavailable",
                message: "OPL Gateway 未返回有效的登录会话令牌"
            )
        }
        return GatewaySession(accessToken: access, refreshToken: refresh)
    }

    public func refreshSession(refreshToken: String) async throws -> GatewaySession {
        let cleanRefresh = refreshToken.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !cleanRefresh.isEmpty else {
            throw OPLGatewayControlError(code: "reauth_required", message: "缺少可用于续期的会话令牌")
        }
        let root = try await requestRecord(
            path: "/auth/refresh",
            method: "POST",
            body: ["refresh_token": .string(cleanRefresh)]
        )
        let access = root["access_token"]?.stringValue
            ?? root["accessToken"]?.stringValue
            ?? root["token"]?.stringValue
        let nextRefresh = root["refresh_token"]?.stringValue
            ?? root["refreshToken"]?.stringValue
        guard let access, let nextRefresh else {
            throw OPLGatewayControlError(
                code: "reauth_required",
                message: "已保存的 OPL Gateway 会话已过期，请重新登录"
            )
        }
        return GatewaySession(accessToken: access, refreshToken: nextRefresh)
    }

    public func logout(accessToken: String?) async {
        guard let token = accessToken, !token.isEmpty else { return }
        _ = try? await sendControlRequest(
            path: "/auth/logout",
            method: "POST",
            accessToken: token,
            body: [:]
        )
    }

    public func profile(accessToken: String) async throws -> GatewayProfile {
        let root = try await requestRecord(path: "/user/profile", accessToken: accessToken)
        let user = root["user"]?.objectValue ?? root
        return GatewayProfile(
            userId: user["id"]?.identifierValue ?? user["user_id"]?.identifierValue ?? user["userId"]?.identifierValue,
            displayName: user["username"]?.stringValue ?? user["name"]?.stringValue ?? user["display_name"]?.stringValue,
            email: user["email"]?.stringValue,
            status: user["status"]?.stringValue ?? "active",
            balanceAmount: user["balance"]?.doubleValue ?? user["balance_amount"]?.doubleValue ?? root["balance"]?.doubleValue,
            balanceCurrency: user["currency"]?.stringValue ?? root["currency"]?.stringValue ?? "USD"
        )
    }

    public func usage(accessToken: String) async throws -> GatewayUsage {
        let root = try await requestRecord(path: "/usage/dashboard/stats", accessToken: accessToken)
        return GatewayUsage(
            todayTokens: root["today_tokens"]?.int64Value ?? root["todayTokens"]?.int64Value,
            totalTokens: root["total_tokens"]?.int64Value ?? root["totalTokens"]?.int64Value,
            todayCost: root["today_actual_cost"]?.doubleValue ?? root["todayCost"]?.doubleValue,
            totalCost: root["total_actual_cost"]?.doubleValue ?? root["totalCost"]?.doubleValue,
            currency: root["currency"]?.stringValue ?? "USD"
        )
    }

    public func availableGroups(accessToken: String) async throws -> [GatewayAvailableGroup] {
        let payload = try await sendControlRequest(path: "/groups/available", accessToken: accessToken)
        let entries = Self.extractList(from: payload, fields: ["groups", "items"])
        return entries.compactMap { entry in
            guard let obj = entry.objectValue,
                  let id = obj["id"]?.identifierValue ?? obj["group_id"]?.identifierValue ?? obj["groupId"]?.identifierValue else {
                return nil
            }
            let label = obj["name"]?.stringValue ?? obj["label"]?.stringValue ?? id
            let descriptor = GatewayGroupCatalog.descriptor(forSlugOrLabel: label)
            let rate = obj["rate_multiplier"]?.doubleValue ?? obj["rateMultiplier"]?.doubleValue
            return GatewayAvailableGroup(
                id: id,
                slug: descriptor.slug,
                label: label,
                rateMultiplier: rate,
                raw: obj
            )
        }
    }

    public func listKeys(accessToken: String, search: String = "") async throws -> [GatewayManagedKey] {
        let encodedSearch = search.addingPercentEncoding(withAllowedCharacters: .urlQueryAllowed) ?? ""
        let payload = try await sendControlRequest(
            path: "/keys?search=\(encodedSearch)&page_size=100",
            accessToken: accessToken
        )
        let entries = Self.extractList(from: payload, fields: ["keys", "items"])
        return entries.compactMap { entry in
            guard let outer = entry.objectValue else { return nil }
            let candidate = outer["key"]?.objectValue ?? outer
            return Self.normalizeKey(candidate)
        }
    }

    public func createKey(
        accessToken: String,
        name: String,
        groupId: String?
    ) async throws -> GatewayManagedKey {
        var body: [String: JSONValue] = ["name": .string(name)]
        if let groupId {
            if let numeric = Int64(groupId), numeric > 0 {
                body["group_id"] = .int(numeric)
            } else if !groupId.isEmpty {
                body["group_id"] = .string(groupId)
            }
        }
        let root = try await requestRecord(
            path: "/keys",
            method: "POST",
            accessToken: accessToken,
            body: body
        )
        let candidate = root["key"]?.objectValue ?? root
        guard let normalized = Self.normalizeKey(candidate) else {
            throw OPLGatewayControlError(
                code: "key_unavailable",
                message: "OPL Gateway 已响应创建请求但未返回可用分组密钥"
            )
        }
        return normalized
    }

    /// Updates a key via `PUT /keys/{id}`, strictly preserving all unknown server fields on `key.raw`
    /// (`expires_at`, `quota`, `ip_whitelist`, `model_allowlist`, etc.) per `opl-dsh` protocol rules.
    public func updateKey(
        accessToken: String,
        key: GatewayManagedKey,
        name: String? = nil,
        status: String? = nil
    ) async throws -> GatewayManagedKey? {
        var body = key.raw
        body["name"] = .string(name ?? key.name)
        body["status"] = .string(status ?? key.status)
        if let groupId = key.groupId {
            if let numeric = Int64(groupId), numeric > 0 {
                body["group_id"] = .int(numeric)
            } else if !groupId.isEmpty {
                body["group_id"] = .string(groupId)
            }
        }
        let encodedID = key.id.addingPercentEncoding(withAllowedCharacters: .urlPathAllowed) ?? key.id
        let payload = try await sendControlRequest(
            path: "/keys/\(encodedID)",
            method: "PUT",
            accessToken: accessToken,
            body: body
        )
        let unwrapped = Self.unwrapEnvelope(payload)
        if let obj = unwrapped.objectValue {
            return Self.normalizeKey(obj["key"]?.objectValue ?? obj)
        }
        return nil
    }

    /// Discovers real models exposed by an upstream protocol group using its independent `sk-*` key.
    /// - OpenAI/Anthropic compatible groups query `GET <inferenceOrigin>/v1/models`.
    /// - Gemini native group queries `GET <inferenceOrigin>/v1beta/models`.
    public func discoverModels(
        forGroupSlug groupSlug: String,
        apiKey: String
    ) async throws -> (models: [String], endpoint: String) {
        let cleanKey = apiKey.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !cleanKey.isEmpty else {
            throw OPLGatewayControlError(
                code: "missing_credentials",
                message: "分组 \(groupSlug) 尚未配置独立 API Key"
            )
        }
        let descriptor = GatewayGroupCatalog.descriptor(forSlugOrLabel: groupSlug)
        let path = descriptor.discoveryKind == .geminiNative ? "/v1beta/models" : "/v1/models"
        let endpoint = "\(inferenceOrigin)\(path)"
        guard let url = URL(string: endpoint) else {
            throw OPLGatewayControlError(code: "invalid_endpoint", message: "无效的模型探测地址：\(endpoint)")
        }

        var request = URLRequest(url: url)
        request.httpMethod = "GET"
        request.timeoutInterval = requestTimeout
        request.setValue("application/json", forHTTPHeaderField: "Accept")
        request.setValue("Bearer \(cleanKey)", forHTTPHeaderField: "Authorization")
        if descriptor.discoveryKind == .geminiNative {
            request.setValue(cleanKey, forHTTPHeaderField: "x-goog-api-key")
        }

        let (data, response): (Data, HTTPURLResponse)
        do {
            (data, response) = try await transport.send(request)
        } catch let error as OPLGatewayControlError {
            throw error
        } catch {
            throw OPLGatewayControlError(
                code: "network_unreachable",
                message: "无法连接 OPL Gateway 模型探测端点（\(error.localizedDescription)）"
            )
        }

        guard (200...299).contains(response.statusCode) else {
            let code = Self.failureCode(forStatus: response.statusCode)
            throw OPLGatewayControlError(
                code: code,
                message: "分组 \(descriptor.displayName) 模型探测失败（HTTP \(response.statusCode)）",
                status: response.statusCode
            )
        }

        guard data.count <= Self.maxResponseBytes else {
            throw OPLGatewayControlError(code: "response_too_large", message: "模型列表响应体积超出限制")
        }
        guard !data.isEmpty else {
            return ([], endpoint)
        }

        let parsed: JSONValue
        do {
            parsed = try JSONDecoder().decode(JSONValue.self, from: data)
        } catch {
            throw OPLGatewayControlError(code: "response_invalid", message: "模型探测端点返回了无效 JSON")
        }

        let models = Self.parseDiscoveredModelIDs(from: parsed, discoveryKind: descriptor.discoveryKind)
        return (models, endpoint)
    }

    public static func parseDiscoveredModelIDs(
        from rootValue: JSONValue,
        discoveryKind: GatewayModelDiscoveryKind
    ) -> [String] {
        let unwrapped = unwrapEnvelope(rootValue)
        var seen = Set<String>()
        var ordered: [String] = []

        func appendID(_ raw: String?) {
            guard var candidate = raw?.trimmingCharacters(in: .whitespacesAndNewlines),
                  !candidate.isEmpty else { return }
            if candidate.hasPrefix("models/") {
                candidate = String(candidate.dropFirst("models/".count))
            }
            guard !candidate.isEmpty, !seen.contains(candidate) else { return }
            seen.insert(candidate)
            ordered.append(candidate)
        }

        if let items = unwrapped.arrayValue {
            for item in items {
                if let str = item.stringValue {
                    appendID(str)
                } else if let obj = item.objectValue {
                    if discoveryKind == .geminiNative {
                        appendID(obj["name"]?.stringValue ?? obj["id"]?.stringValue)
                    } else {
                        appendID(obj["id"]?.stringValue ?? obj["name"]?.stringValue)
                    }
                }
            }
            return ordered
        }

        if let obj = unwrapped.objectValue {
            let primaryFields = discoveryKind == .geminiNative
                ? ["models", "data", "items"]
                : ["data", "models", "items"]
            for field in primaryFields {
                if let list = obj[field]?.arrayValue {
                    for entry in list {
                        if let str = entry.stringValue {
                            appendID(str)
                        } else if let modelObj = entry.objectValue {
                            if discoveryKind == .geminiNative {
                                appendID(modelObj["name"]?.stringValue ?? modelObj["id"]?.stringValue)
                            } else {
                                appendID(modelObj["id"]?.stringValue ?? modelObj["name"]?.stringValue)
                            }
                        }
                    }
                    if !ordered.isEmpty {
                        return ordered
                    }
                }
            }
        }

        return ordered
    }

    // MARK: - Internal Transport Helpers

    private func requestRecord(
        path: String,
        method: String = "GET",
        accessToken: String? = nil,
        body: [String: JSONValue]? = nil
    ) async throws -> [String: JSONValue] {
        let payload = try await sendControlRequest(
            path: path,
            method: method,
            accessToken: accessToken,
            body: body
        )
        return Self.unwrapEnvelope(payload).objectValue ?? [:]
    }

    private func sendControlRequest(
        path: String,
        method: String = "GET",
        accessToken: String? = nil,
        body: [String: JSONValue]? = nil
    ) async throws -> JSONValue {
        let normalizedPath = path.hasPrefix("/") ? path : "/\(path)"
        guard let url = URL(string: "\(controlBaseURL)\(normalizedPath)") else {
            throw OPLGatewayControlError(code: "invalid_endpoint", message: "无效的 OPL Gateway 控制面地址")
        }

        let maxAttempts = method == "GET" ? 2 : 1
        var lastError: Error?

        for attempt in 0..<maxAttempts {
            var request = URLRequest(url: url)
            request.httpMethod = method
            request.timeoutInterval = requestTimeout
            request.setValue("application/json", forHTTPHeaderField: "Accept")
            if let accessToken, !accessToken.isEmpty {
                request.setValue("Bearer \(accessToken)", forHTTPHeaderField: "Authorization")
            }
            if let body {
                request.setValue("application/json", forHTTPHeaderField: "Content-Type")
                request.httpBody = try JSONEncoder().encode(JSONValue.object(body))
            }

            do {
                let (data, response) = try await transport.send(request)
                if !(200...299).contains(response.statusCode) {
                    let code = Self.failureCode(forStatus: response.statusCode)
                    throw OPLGatewayControlError(
                        code: code,
                        message: Self.rejectionMessage(forCode: code, status: response.statusCode),
                        status: response.statusCode
                    )
                }
                guard data.count <= Self.maxResponseBytes else {
                    throw OPLGatewayControlError(
                        code: "response_too_large",
                        message: "OPL Gateway 返回响应过大"
                    )
                }
                if data.isEmpty {
                    return .object([:])
                }
                let parsed: JSONValue
                do {
                    parsed = try JSONDecoder().decode(JSONValue.self, from: data)
                } catch {
                    throw OPLGatewayControlError(
                        code: "response_invalid",
                        message: "OPL Gateway 返回了无法解析的响应"
                    )
                }
                if let obj = parsed.objectValue, let envCode = obj["code"] {
                    let isOK: Bool
                    switch envCode {
                    case .int(0), .int(200):
                        isOK = true
                    case .string(let s) where s == "0" || s == "200" || s.lowercased() == "success":
                        isOK = true
                    default:
                        isOK = false
                    }
                    if !isOK {
                        let msg = obj["message"]?.stringValue ?? "OPL Gateway 拒绝了该请求"
                        throw OPLGatewayControlError(code: "request_rejected", message: msg)
                    }
                }
                return parsed
            } catch let controlError as OPLGatewayControlError {
                lastError = controlError
                let retryable = controlError.status != nil
                    && ((controlError.status ?? 0) >= 500 || controlError.status == 429)
                if !retryable || attempt + 1 >= maxAttempts {
                    throw controlError
                }
            } catch {
                lastError = error
                if attempt + 1 >= maxAttempts {
                    break
                }
            }
        }

        if let controlError = lastError as? OPLGatewayControlError {
            throw controlError
        }
        let nsError = lastError as NSError?
        let isTimeout = nsError?.domain == NSURLErrorDomain && nsError?.code == NSURLErrorTimedOut
        throw OPLGatewayControlError(
            code: isTimeout ? "network_timeout" : "network_unreachable",
            message: isTimeout ? "连接 OPL Gateway 超时" : "无法连接 OPL Gateway"
        )
    }

    private static func unwrapEnvelope(_ value: JSONValue) -> JSONValue {
        guard let obj = value.objectValue else { return value }
        if let data = obj["data"], data != .null { return data }
        if let result = obj["result"], result != .null { return result }
        return value
    }

    private static func extractList(from value: JSONValue, fields: [String]) -> [JSONValue] {
        let inner = unwrapEnvelope(value)
        if let array = inner.arrayValue {
            return array
        }
        if let obj = inner.objectValue {
            for field in fields {
                if let array = obj[field]?.arrayValue {
                    return array
                }
            }
        }
        return []
    }

    private static func normalizeKey(_ obj: [String: JSONValue]) -> GatewayManagedKey? {
        guard let id = obj["id"]?.identifierValue ?? obj["key_id"]?.identifierValue ?? obj["keyId"]?.identifierValue,
              let name = obj["name"]?.stringValue,
              let key = obj["key"]?.stringValue ?? obj["api_key"]?.stringValue ?? obj["apiKey"]?.stringValue else {
            return nil
        }
        let status = obj["status"]?.stringValue ?? "active"
        let groupId = obj["group_id"]?.identifierValue ?? obj["groupId"]?.identifierValue
        return GatewayManagedKey(
            id: id,
            name: name,
            key: key,
            status: status,
            groupId: groupId,
            raw: obj
        )
    }

    private static func failureCode(forStatus status: Int) -> String {
        switch status {
        case 401: return "invalid_credentials"
        case 403: return "account_disabled"
        case 409: return "gateway_conflict"
        case 422: return "request_rejected"
        case 429: return "rate_limited"
        case 500...599: return "gateway_unavailable"
        default: return "request_failed"
        }
    }

    private static func rejectionMessage(forCode code: String, status: Int) -> String {
        switch code {
        case "invalid_credentials":
            return "账户邮箱、密码或认证令牌无效（HTTP 401）"
        case "account_disabled":
            return "当前账户或分组权限已被禁用（HTTP 403）"
        case "rate_limited":
            return "请求过于频繁，请稍后重试（HTTP 429）"
        case "gateway_unavailable":
            return "OPL Gateway 服务暂时不可用（HTTP \(status)）"
        default:
            return "OPL Gateway 拒绝了请求（HTTP \(status)）"
        }
    }
}

/// Coordinates `OPLGatewayControlClient`, `GatewaySecretStore`, and `GatewayMetadataStore`
/// with automatic 401 token renewal, host-scoped group key claiming/issuance, and Fail-Open model whitelist caching.
public final class OPLGatewayCoordinator: @unchecked Sendable {
    public let secretStore: GatewaySecretStore
    public let metadataStore: GatewayMetadataStore
    public let transport: GatewayHTTPTransport
    private let lock = NSLock()

    public init(
        secretStore: GatewaySecretStore = FileBackedGatewaySecretStore.defaultStore(),
        metadataStore: GatewayMetadataStore = GatewayMetadataStore(),
        transport: GatewayHTTPTransport = URLSessionGatewayTransport()
    ) {
        self.secretStore = secretStore
        self.metadataStore = metadataStore
        self.transport = transport
    }

    public func currentState() -> GatewayMetadataState {
        metadataStore.load()
    }

    public func isSignedIn() -> Bool {
        secretStore.hasSession()
    }

    public func makeClient(for state: GatewayMetadataState? = nil) -> OPLGatewayControlClient {
        let resolved = state ?? metadataStore.load()
        return OPLGatewayControlClient(
            controlBaseURL: resolved.controlBaseURL,
            inferenceOrigin: resolved.inferenceOrigin,
            transport: transport
        )
    }

    /// Signs in with email + password (never persisting the password), claims/creates group keys if requested,
    /// and probes available models across configured groups.
    @discardableResult
    public func login(
        email: String,
        password: String,
        controlBaseURL: String? = nil,
        claimAllGroups: Bool = true,
        probeModelsAfterLogin: Bool = true
    ) async throws -> GatewayMetadataState {
        var state = metadataStore.load()
        if let customURL = controlBaseURL?.trimmingCharacters(in: .whitespacesAndNewlines), !customURL.isEmpty {
            let tempClient = OPLGatewayControlClient(controlBaseURL: customURL, transport: transport)
            state.controlBaseURL = tempClient.controlBaseURL
            state.inferenceOrigin = tempClient.inferenceOrigin
        }
        let client = makeClient(for: state)
        let session = try await client.login(email: email, password: password)
        try secretStore.writeSession(session)

        let profile = try await client.profile(accessToken: session.accessToken)
        let usage = try? await client.usage(accessToken: session.accessToken)
        let groups = try await client.availableGroups(accessToken: session.accessToken)

        state.account = GatewayAccountSummary(profile: profile, usage: usage)
        state.availableGroups = groups
        state.appendLog(
            category: "gateway.auth",
            message: "已登录 OPL Gateway 账户 \(profile.email ?? email)，开放分组数：\(groups.count)"
        )
        try metadataStore.save(state)

        if claimAllGroups {
            state = try await claimOrCreateAllAuthorizedGroupKeys()
        }
        if probeModelsAfterLogin {
            let probeOutcome = await probeAllConfiguredGroups(recordDiffBanner: false)
            state = probeOutcome.state
        }
        return state
    }

    /// Clears session tokens from Keychain without wiping local agent files or cached models.
    @discardableResult
    public func logout(clearGroupKeysFromVault: Bool = false) async throws -> GatewayMetadataState {
        var state = metadataStore.load()
        let session = try? secretStore.readSession()
        let client = makeClient(for: state)
        await client.logout(accessToken: session?.accessToken)
        try secretStore.clearSession()
        if clearGroupKeysFromVault {
            for slug in state.managedGroupKeys.keys {
                try? secretStore.deleteGroupKey(slug)
            }
            state.managedGroupKeys.removeAll()
        }
        state.account = nil
        state.appendLog(category: "gateway.auth", message: "已注销 OPL Gateway 会话")
        try metadataStore.save(state)
        return state
    }

    /// Refreshes account profile, usage, and available groups with automatic 401 token renewal.
    /// Fail-Open: network errors preserve existing cached account & group metadata.
    @discardableResult
    public func refreshAccountAndGroups() async throws -> GatewayMetadataState {
        var state = metadataStore.load()
        do {
            let (profile, usage, groups) = try await withAuthenticatedClient(state: state) { client, token in
                let p = try await client.profile(accessToken: token)
                let u = try? await client.usage(accessToken: token)
                let g = try await client.availableGroups(accessToken: token)
                return (p, u, g)
            }
            state = metadataStore.load()
            state.account = GatewayAccountSummary(profile: profile, usage: usage)
            state.availableGroups = groups
            state.appendLog(category: "gateway.refresh", message: "已刷新账户概览与 \(groups.count) 个分组状态")
            try metadataStore.save(state)
            return state
        } catch let error as OPLGatewayControlError where error.code == "reauth_required" {
            state = metadataStore.load()
            state.appendLog(category: "gateway.refresh", level: "warning", message: error.message)
            try? metadataStore.save(state)
            throw error
        } catch {
            state = metadataStore.load()
            state.appendLog(
                category: "gateway.refresh",
                level: "warning",
                message: "刷新账户失败（保留本地缓存）：\(error.localizedDescription)"
            )
            try? metadataStore.save(state)
            throw error
        }
    }

    /// Claims an active host-matching key (or adopts an existing active group key when `adoptExistingInGroup` is true),
    /// or creates a new host-scoped key (`OPL Companion · <host> · <groupLabel>`) when none exists.
    @discardableResult
    public func claimOrCreateGroupKey(
        groupSlug: String,
        adoptExistingInGroup: Bool = true,
        forceCreateNew: Bool = false
    ) async throws -> (metadata: GatewayManagedKeyMetadata, created: Bool) {
        var state = metadataStore.load()
        if state.availableGroups.isEmpty {
            state = try await refreshAccountAndGroups()
        }
        let targetSlug = GatewayGroupCatalog.descriptor(forSlugOrLabel: groupSlug).slug
        guard let group = state.availableGroups.first(where: { $0.slug == targetSlug || $0.id == groupSlug }) else {
            throw OPLGatewayControlError(
                code: "group_selection_required",
                message: "当前 OPL Gateway 账户未授权分组 \(groupSlug)"
            )
        }
        let descriptor = GatewayGroupCatalog.descriptor(forSlugOrLabel: group.label)
        let host = state.hostIdentifier
        let canonicalName = GatewayHostIdentity.canonicalKeyName(
            groupKeyLabel: descriptor.keyLabel,
            hostLabel: host
        )

        let (resolvedKey, created) = try await withAuthenticatedClient(state: state) { client, token -> (GatewayManagedKey, Bool) in
            if !forceCreateNew {
                let allKeys = try await client.listKeys(accessToken: token)
                let groupActiveKeys = allKeys.filter {
                    $0.groupId == group.id && $0.status.lowercased() == "active"
                }
                if let hostMatch = groupActiveKeys.first(where: {
                    GatewayHostIdentity.matchesHostKeyName($0.name, groupKeyLabel: descriptor.keyLabel, hostLabel: host)
                }) {
                    return (hostMatch, false)
                }
                if adoptExistingInGroup, let firstActive = groupActiveKeys.first {
                    return (firstActive, false)
                }
            }
            let minted = try await client.createKey(
                accessToken: token,
                name: canonicalName,
                groupId: group.id
            )
            return (minted, true)
        }

        try secretStore.writeGroupKey(resolvedKey.key, for: group.slug)
        var latest = metadataStore.load()
        let meta = resolvedKey.toMetadata(groupSlug: group.slug)
        latest.managedGroupKeys[group.slug] = meta
        latest.appendLog(
            category: "gateway.keys",
            message: "\(created ? "已新建" : "已认领")分组 \(descriptor.displayName) 密钥 \(meta.maskedKey)（\(meta.name)）"
        )
        try metadataStore.save(latest)
        return (meta, created)
    }

    @discardableResult
    public func claimOrCreateAllAuthorizedGroupKeys(adoptExistingInGroup: Bool = true) async throws -> GatewayMetadataState {
        var state = metadataStore.load()
        if state.availableGroups.isEmpty {
            state = try await refreshAccountAndGroups()
        }
        for group in state.availableGroups {
            do {
                _ = try await claimOrCreateGroupKey(
                    groupSlug: group.slug,
                    adoptExistingInGroup: adoptExistingInGroup
                )
            } catch {
                var latest = metadataStore.load()
                latest.appendLog(
                    category: "gateway.keys",
                    level: "warning",
                    message: "分组 \(group.label) 密钥同步跳过：\(error.localizedDescription)"
                )
                try? metadataStore.save(latest)
            }
        }
        return metadataStore.load()
    }

    /// Updates a server-side key status or name while preserving all unknown server fields on `raw`.
    public func updateGroupKeyStatus(
        groupSlug: String,
        newStatus: String,
        newName: String? = nil
    ) async throws {
        let state = metadataStore.load()
        let slug = GatewayGroupCatalog.descriptor(forSlugOrLabel: groupSlug).slug
        try await withAuthenticatedClient(state: state) { client, token in
            let keys = try await client.listKeys(accessToken: token)
            guard let meta = state.managedGroupKeys[slug],
                  let target = keys.first(where: { $0.id == meta.keyId }) else {
                throw OPLGatewayControlError(
                    code: "key_unavailable",
                    message: "未在 OPL Gateway 找到分组 \(slug) 的受管密钥记录"
                )
            }
            _ = try await client.updateKey(
                accessToken: token,
                key: target,
                name: newName,
                status: newStatus
            )
        }
        var updated = metadataStore.load()
        if var meta = updated.managedGroupKeys[slug] {
            meta.status = newStatus
            if let newName { meta.name = newName }
            meta.updatedAt = Date()
            updated.managedGroupKeys[slug] = meta
        }
        updated.appendLog(
            category: "gateway.keys",
            message: "已更新分组 \(slug) 密钥状态为 \(newStatus)"
        )
        try metadataStore.save(updated)
    }

    /// Probes real upstream models for a single group.
    /// Fail-Open: on network/HTTP errors, preserves existing cached models and records scrubbed diagnostic error.
    @discardableResult
    public func probeGroupModels(
        groupSlug: String,
        recordDiffBanner: Bool = true
    ) async -> (cache: GatewayGroupModelCache?, diff: GatewayModelWhitelistDiff?, error: String?) {
        let descriptor = GatewayGroupCatalog.descriptor(forSlugOrLabel: groupSlug)
        let slug = descriptor.slug
        var state = metadataStore.load()
        let previousModels = state.modelCache[slug]?.modelIDs

        guard let apiKey = try? secretStore.readGroupKey(slug), !apiKey.isEmpty else {
            let errMsg = "分组 \(descriptor.displayName) 尚未在钥匙串中保存 API Key"
            return (state.modelCache[slug], nil, errMsg)
        }

        let client = makeClient(for: state)
        do {
            let (discovered, endpoint) = try await client.discoverModels(
                forGroupSlug: slug,
                apiKey: apiKey
            )
            state = metadataStore.load()
            // If upstream returned empty list unexpectedly, fail-open to previous cache if non-empty.
            if discovered.isEmpty, let existing = state.modelCache[slug], !existing.modelIDs.isEmpty {
                var preserved = existing
                preserved.lastError = "上游返回空模型列表，已保留上次缓存"
                state.modelCache[slug] = preserved
                try? metadataStore.save(state)
                return (preserved, nil, preserved.lastError)
            }

            let cache = GatewayGroupModelCache(
                groupSlug: slug,
                modelIDs: discovered,
                probedAt: Date(),
                endpoint: endpoint,
                lastError: nil
            )
            state.modelCache[slug] = cache

            var diffResult: GatewayModelWhitelistDiff?
            if let previous = previousModels, Set(previous) != Set(discovered) {
                let prevSet = Set(previous)
                let currSet = Set(discovered)
                let added = discovered.filter { !prevSet.contains($0) }
                let removed = previous.filter { !currSet.contains($0) }
                let diff = GatewayModelWhitelistDiff(
                    groupSlug: slug,
                    groupDisplayName: descriptor.displayName,
                    addedModels: added,
                    removedModels: removed,
                    previousModels: previous,
                    currentModels: discovered,
                    affectedTargets: GatewayGroupCatalog.affectedTargets(forGroupSlug: slug)
                )
                diffResult = diff
                if recordDiffBanner, diff.hasChanges {
                    state.pendingModelChanges.removeAll { $0.groupSlug == slug }
                    state.pendingModelChanges.append(diff)
                }
                state.appendLog(
                    category: "gateway.models",
                    message: "检测到分组 \(descriptor.displayName) 模型白名单变更：\(diff.summaryText)"
                )
            } else {
                state.appendLog(
                    category: "gateway.models",
                    message: "已探测分组 \(descriptor.displayName) 可用模型（\(discovered.count) 个）：\(discovered.joined(separator: ", "))"
                )
            }

            try? metadataStore.save(state)
            return (cache, diffResult, nil)
        } catch {
            // Fail-Open: keep existing cached model list intact!
            let scrubbed = GatewayRedaction.scrubText(error.localizedDescription)
            state = metadataStore.load()
            if var existing = state.modelCache[slug] {
                existing.lastError = scrubbed
                state.modelCache[slug] = existing
            }
            state.appendLog(
                category: "gateway.models",
                level: "warning",
                message: "分组 \(descriptor.displayName) 模型探测失败（已保留旧缓存）：\(scrubbed)"
            )
            try? metadataStore.save(state)
            return (state.modelCache[slug], nil, scrubbed)
        }
    }

    /// Probes all groups that currently hold a key in `secretStore`.
    @discardableResult
    public func probeAllConfiguredGroups(
        recordDiffBanner: Bool = true
    ) async -> (state: GatewayMetadataState, diffs: [GatewayModelWhitelistDiff]) {
        let initial = metadataStore.load()
        var candidateSlugs: [String] = []
        for group in GatewayGroupCatalog.knownGroups where secretStore.hasGroupKey(group.slug) {
            candidateSlugs.append(group.slug)
        }
        for group in initial.availableGroups where !candidateSlugs.contains(group.slug) {
            if secretStore.hasGroupKey(group.slug) {
                candidateSlugs.append(group.slug)
            }
        }
        var diffs: [GatewayModelWhitelistDiff] = []
        for slug in candidateSlugs {
            let outcome = await probeGroupModels(groupSlug: slug, recordDiffBanner: recordDiffBanner)
            if let diff = outcome.diff, diff.hasChanges {
                diffs.append(diff)
            }
        }
        return (metadataStore.load(), diffs)
    }

    public func clearPendingModelChanges(forGroupSlugs slugs: Set<String>? = nil) throws {
        var state = metadataStore.load()
        if let slugs {
            state.pendingModelChanges.removeAll { slugs.contains($0.groupSlug) }
        } else {
            state.pendingModelChanges.removeAll()
        }
        try metadataStore.save(state)
    }

    // MARK: - Authenticated Execution & Automatic 401 Token Renewal

    private func withAuthenticatedClient<T>(
        state: GatewayMetadataState,
        operation: (OPLGatewayControlClient, String) async throws -> T
    ) async throws -> T {
        let client = makeClient(for: state)
        guard var session = try secretStore.readSession() else {
            throw OPLGatewayControlError(
                code: "reauth_required",
                message: "尚未登录 OPL Gateway，请先登录账户"
            )
        }

        if session.accessToken.isEmpty {
            session = try await renewOrClearSession(client: client, refreshToken: session.refreshToken)
        }

        do {
            return try await operation(client, session.accessToken)
        } catch let error as OPLGatewayControlError where error.status == 401 {
            let renewed = try await renewOrClearSession(client: client, refreshToken: session.refreshToken)
            return try await operation(client, renewed.accessToken)
        }
    }

    private func renewOrClearSession(
        client: OPLGatewayControlClient,
        refreshToken: String
    ) async throws -> GatewaySession {
        do {
            let renewed = try await client.refreshSession(refreshToken: refreshToken)
            try secretStore.writeSession(renewed)
            return renewed
        } catch let error as OPLGatewayControlError {
            if error.status == 401 || error.status == 403 || error.code == "reauth_required" {
                try? secretStore.clearSession()
            }
            throw error
        }
    }
}
