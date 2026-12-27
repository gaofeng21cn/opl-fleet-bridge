@testable import CodexModelCore
import Foundation
import Testing

final class MockGatewayTransport: GatewayHTTPTransport, @unchecked Sendable {
    typealias Handler = @Sendable (URLRequest) throws -> (Int, [String: Any])

    private let lock = NSLock()
    private var handler: Handler

    init(handler: @escaping Handler) {
        self.handler = handler
    }

    func setHandler(_ next: @escaping Handler) {
        lock.lock()
        handler = next
        lock.unlock()
    }

    func send(_ request: URLRequest) async throws -> (Data, HTTPURLResponse) {
        let currentHandler: Handler = {
            lock.lock()
            defer { lock.unlock() }
            return handler
        }()

        let url = try #require(request.url)
        let (status, jsonObj) = try currentHandler(request)
        let data = try JSONSerialization.data(withJSONObject: jsonObj)
        let http = HTTPURLResponse(
            url: url,
            statusCode: status,
            httpVersion: "HTTP/1.1",
            headerFields: ["Content-Type": "application/json"]
        )!
        return (data, http)
    }
}

@Suite("OPLGatewayControl Mock HTTP Lifecycle")
struct OPLGatewayControlTests {
    @Test("Control-plane login, group discovery, host claim/create, unknown-field preservation, 401 renewal, and fail-open model cache")
    func controlPlaneFullFlow() async throws {
        let tempDir = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString, isDirectory: true)
        defer { try? FileManager.default.removeItem(at: tempDir) }
        try FileManager.default.createDirectory(at: tempDir, withIntermediateDirectories: true)

        let secretStore = InMemorySecretStore()
        let stateURL = tempDir.appendingPathComponent("gateway-state.json")
        let metadataStore = GatewayMetadataStore(fileURL: stateURL)
        try metadataStore.save(GatewayMetadataState(hostIdentifier: "studio-mac"))

        let claimedDeepSeekVal = SyntheticTestFixture.key("dsclam")
        let mintedCodexVal = SyntheticTestFixture.key("grp002")
        let mintedClaudeVal = SyntheticTestFixture.key("grp003")
        let mintedGeminiVal = SyntheticTestFixture.key("grp004")
        let mintedFutureVal = SyntheticTestFixture.key("grp099")

        let counterLock = NSLock()
        var expiredTokenTriggered = false
        var lastUpdatedBody: [String: Any]?

        let transport = MockGatewayTransport { request in
            let url = request.url!
            let path = url.path
            let authHeader = request.value(forHTTPHeaderField: "Authorization") ?? ""

            switch (request.httpMethod ?? "GET", path) {
            case ("POST", "/api/v1/auth/login"):
                return (200, [
                    "code": 0,
                    "data": [
                        "access_token": "session-v1",
                        "refresh_token": "refresh-v1",
                        "extra_server_field": "kept-forward-compatible"
                    ]
                ])

            case ("POST", "/api/v1/auth/refresh"):
                return (200, [
                    "code": 0,
                    "data": [
                        "access_token": "session-v2",
                        "refresh_token": "refresh-v2"
                    ]
                ])

            case ("GET", "/api/v1/user/profile"):
                counterLock.lock()
                let expired = expiredTokenTriggered && authHeader.hasSuffix("session-v1")
                counterLock.unlock()
                if expired {
                    return (401, ["code": 401, "message": "expired"])
                }
                return (200, [
                    "code": 0,
                    "data": [
                        "user": [
                            "id": 108,
                            "username": "Lab Operator",
                            "email": "operator@example.org",
                            "status": "active",
                            "balance": 128.50,
                            "currency": "USD",
                            "future_tier": "ultra"
                        ]
                    ]
                ])

            case ("GET", "/api/v1/usage/dashboard/stats"):
                return (200, [
                    "code": 0,
                    "data": [
                        "today_tokens": 42_500,
                        "total_tokens": 9_850_000,
                        "today_actual_cost": 0.85,
                        "total_actual_cost": 46.20,
                        "currency": "USD"
                    ]
                ])

            case ("GET", "/api/v1/groups/available"):
                return (200, [
                    "code": 0,
                    "data": [
                        "groups": [
                            ["id": 1, "name": "DeepSeek", "rate_multiplier": 1.0, "unknown_flag": true],
                            ["id": 2, "name": "OpenAI 协议", "rate_multiplier": 1.2],
                            ["id": 3, "name": "Claude", "rate_multiplier": 1.5],
                            ["id": 4, "name": "Gemini", "rate_multiplier": 0.8],
                            ["id": 99, "name": "FutureProtocol", "rate_multiplier": 2.0]
                        ]
                    ]
                ])

            case ("GET", "/api/v1/keys"):
                return (200, [
                    "code": 0,
                    "data": [
                        "keys": [
                            [
                                "id": 501,
                                "name": "OPL DSH · studio-mac · DeepSeek",
                                "key": claimedDeepSeekVal,
                                "status": "active",
                                "group_id": 1,
                                "expires_at": "2028-12-31T00:00:00Z",
                                "quota_limit": 999_999,
                                "custom_allowlist": ["deepseek-flash"]
                            ]
                        ]
                    ]
                ])

            case ("POST", "/api/v1/keys"):
                let body = (try? JSONSerialization.jsonObject(with: request.httpBody ?? Data())) as? [String: Any] ?? [:]
                let gid = body["group_id"] as? Int ?? 0
                let name = body["name"] as? String ?? "created"
                let val: String
                switch gid {
                case 2: val = mintedCodexVal
                case 3: val = mintedClaudeVal
                case 4: val = mintedGeminiVal
                default: val = mintedFutureVal
                }
                return (200, [
                    "code": 0,
                    "data": [
                        "id": 600 + gid,
                        "name": name,
                        "key": val,
                        "status": "active",
                        "group_id": gid
                    ]
                ])

            case ("PUT", "/api/v1/keys/501"):
                let body = (try? JSONSerialization.jsonObject(with: request.httpBody ?? Data())) as? [String: Any]
                counterLock.lock()
                lastUpdatedBody = body
                counterLock.unlock()
                return (200, ["code": 0, "data": body ?? [:]])

            case ("GET", "/v1beta/models"):
                let googHeader = request.value(forHTTPHeaderField: "x-goog-api-key") ?? ""
                if googHeader.isEmpty {
                    return (401, ["error": "unauthorized"])
                }
                return (200, [
                    "models": [
                        ["name": "models/gemini-4-neon", "displayName": "Gemini 4 Neon"]
                    ]
                ])

            case ("GET", "/v1/models"):
                if authHeader.contains(claimedDeepSeekVal) {
                    return (200, ["data": [["id": "deepseek-flash"]]])
                }
                if authHeader.contains(mintedCodexVal) {
                    return (200, ["data": [["id": "gpt-6.2-sol"], ["id": "gpt-6.2-astra"]]])
                }
                if authHeader.contains(mintedClaudeVal) {
                    return (200, ["data": [["id": "claude-opus-5-5"]]])
                }
                return (200, ["data": [["id": "quantum-1"]]])

            default:
                return (404, ["code": 404])
            }
        }

        let coordinator = OPLGatewayCoordinator(
            secretStore: secretStore,
            metadataStore: metadataStore,
            transport: transport
        )

        let loginInput = SyntheticTestFixture.credential("user-input")
        let state = try await coordinator.login(
            email: "operator@example.org",
            password: loginInput,
            claimAllGroups: true,
            probeModelsAfterLogin: true
        )

        let diskJSON = try String(contentsOf: stateURL, encoding: .utf8)
        #expect(!diskJSON.contains(loginInput))
        #expect(!diskJSON.contains(claimedDeepSeekVal))
        #expect(!diskJSON.contains(mintedGeminiVal))

        #expect(state.account?.profile.email == "operator@example.org")
        #expect(state.account?.profile.balanceAmount == 128.50)
        #expect(state.account?.usage?.todayTokens == 42_500)
        #expect(state.availableGroups.count == 5)
        #expect(state.availableGroups.contains { $0.slug == "codex" })
        #expect(state.availableGroups.contains { $0.slug == "futureprotocol" })

        #expect(state.managedGroupKeys["deepseek"]?.keyId == "501")
        #expect(try secretStore.readGroupKey("deepseek") == claimedDeepSeekVal)
        #expect(try secretStore.readGroupKey("gemini") == mintedGeminiVal)

        #expect(state.modelCache["gemini"]?.modelIDs == ["gemini-4-neon"])
        #expect(state.modelCache["codex"]?.modelIDs == ["gpt-6.2-sol", "gpt-6.2-astra"])
        #expect(state.modelCache["deepseek"]?.modelIDs == ["deepseek-flash"])

        try await coordinator.updateGroupKeyStatus(groupSlug: "deepseek", newStatus: "active")
        let captured = try #require(lastUpdatedBody)
        #expect(captured["expires_at"] as? String == "2028-12-31T00:00:00Z")
        #expect(captured["quota_limit"] as? Int == 999_999)
        #expect(captured["custom_allowlist"] as? [String] == ["deepseek-flash"])

        counterLock.lock()
        expiredTokenTriggered = true
        counterLock.unlock()
        let renewed = try await coordinator.refreshAccountAndGroups()
        #expect(renewed.account?.profile.displayName == "Lab Operator")
        #expect(try secretStore.readSession()?.accessToken == "session-v2")

        transport.setHandler { _ in
            throw URLError(.notConnectedToInternet)
        }
        let offline = await coordinator.probeGroupModels(groupSlug: "gemini")
        #expect(offline.cache?.modelIDs == ["gemini-4-neon"])
        #expect(offline.error != nil)
    }

    @Test func agentTargetRequiredGroupDisplayNameUsesTitleCaseLabels() {
        #expect(AgentTargetID.codex.requiredGroupDisplayName == "Codex")
        #expect(AgentTargetID.agy.requiredGroupDisplayName == "Gemini")
        #expect(AgentTargetID.claudeCode.requiredGroupDisplayName == "Claude")
        #expect(AgentTargetID.deepSeekHarness.requiredGroupDisplayName == "DeepSeek")
        #expect(AgentTargetID.crommaCode.requiredGroupDisplayName == "Gemini · DeepSeek")
    }

    @Test("Interactive 2FA challenge login and peer SSO session import")
    func twoFactorLoginAndPeerSessionImport() async throws {
        let tempDir = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString, isDirectory: true)
        defer { try? FileManager.default.removeItem(at: tempDir) }
        try FileManager.default.createDirectory(at: tempDir, withIntermediateDirectories: true)

        let secretStore = InMemorySecretStore()
        let metadataStore = GatewayMetadataStore(fileURL: tempDir.appendingPathComponent("gateway-state.json"))
        let transport = MockGatewayTransport { request in
            let path = request.url!.path
            switch (request.httpMethod ?? "GET", path) {
            case ("POST", "/api/v1/auth/login"):
                return (200, [
                    "code": 0,
                    "data": [
                        "requires_2fa": true,
                        "temp_token": "challenge-token-1"
                    ]
                ])
            case ("POST", "/api/v1/auth/login/2fa"):
                let body = (try? JSONSerialization.jsonObject(with: request.httpBody ?? Data())) as? [String: Any] ?? [:]
                #expect(body["temp_token"] as? String == "challenge-token-1")
                #expect(body["totp_code"] as? String == "654321")
                return (200, [
                    "code": 0,
                    "data": [
                        "access_token": "2fa-access-1",
                        "refresh_token": "2fa-refresh-1"
                    ]
                ])
            case ("GET", "/api/v1/user/profile"):
                return (200, [
                    "code": 0,
                    "data": [
                        "user": [
                            "id": 208,
                            "username": "SSO Operator",
                            "email": "sso@example.org",
                            "status": "active"
                        ]
                    ]
                ])
            case ("GET", "/api/v1/usage/dashboard/stats"):
                return (200, ["code": 0, "data": ["today_tokens": 1_000, "currency": "USD"]])
            case ("GET", "/api/v1/groups/available"):
                return (200, ["code": 0, "data": ["groups": []]])
            default:
                return (404, ["code": 404])
            }
        }

        let coordinator = OPLGatewayCoordinator(
            secretStore: secretStore,
            metadataStore: metadataStore,
            transport: transport,
            homeDirectory: tempDir,
            environment: [:]
        )

        let challenge = try await coordinator.beginLogin(
            email: "sso@example.org",
            password: SyntheticTestFixture.credential("2fa-input"),
            claimAllGroups: false,
            probeModelsAfterLogin: false
        )
        let tempToken: String
        switch challenge {
        case .twoFactorRequired(let token):
            tempToken = token
        case .authenticated:
            Issue.record("Expected 2FA challenge")
            return
        }
        #expect(tempToken == "challenge-token-1")

        let verified = try await coordinator.verifyTwoFactorLogin(
            tempToken: tempToken,
            totpCode: "654321",
            claimAllGroups: false,
            probeModelsAfterLogin: false
        )
        #expect(verified.account?.profile.email == "sso@example.org")
        #expect(try secretStore.readSession()?.accessToken == "2fa-access-1")

        let imported = try await coordinator.importSession(
            accessToken: "peer-link-access",
            refreshToken: "peer-link-refresh",
            claimAllGroups: false,
            probeModelsAfterLogin: false
        )
        #expect(imported.account?.profile.email == "sso@example.org")
        #expect(try secretStore.readSession() == GatewaySession(
            accessToken: "peer-link-access",
            refreshToken: "peer-link-refresh"
        ))
    }

    @Test("Local OPL Cloud session reuse rotates refresh_token under 0600 account.lock and preserves opld fields")
    func localOPLSessionReuseRotatesRefreshTokenSafely() async throws {
        let tempHome = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString, isDirectory: true)
        defer { try? FileManager.default.removeItem(at: tempHome) }
        let gatewayDir = tempHome.appendingPathComponent("Library/Application Support/OPL/opl/gateway", isDirectory: true)
        try FileManager.default.createDirectory(
            at: gatewayDir,
            withIntermediateDirectories: true,
            attributes: [.posixPermissions: 0o700]
        )
        let credsURL = gatewayDir.appendingPathComponent("credentials.json")
        let initialRecord: [String: Any] = [
            "surface_kind": "opl_gateway_credentials.v1",
            "refresh_token": "opld-refresh-initial",
            "account_email": "local-opl@example.org",
            "extra_opld_field": "preserved"
        ]
        let initialData = try JSONSerialization.data(withJSONObject: initialRecord, options: [.prettyPrinted])
        try initialData.write(to: credsURL)
        try FileManager.default.setAttributes([.posixPermissions: 0o600], ofItemAtPath: credsURL.path)

        let secretStore = InMemorySecretStore()
        let metadataStore = GatewayMetadataStore(fileURL: tempHome.appendingPathComponent("gateway-state.json"))
        let transport = MockGatewayTransport { request in
            let path = request.url!.path
            switch (request.httpMethod ?? "GET", path) {
            case ("POST", "/api/v1/auth/refresh"):
                let body = (try? JSONSerialization.jsonObject(with: request.httpBody ?? Data())) as? [String: Any] ?? [:]
                #expect(body["refresh_token"] as? String == "opld-refresh-initial")
                return (200, [
                    "code": 0,
                    "data": [
                        "access_token": "reused-access-v2",
                        "refresh_token": "opld-refresh-rotated-v2"
                    ]
                ])
            case ("GET", "/api/v1/user/profile"):
                return (200, [
                    "code": 0,
                    "data": [
                        "user": [
                            "id": 308,
                            "username": "Local OPL User",
                            "email": "local-opl@example.org",
                            "status": "active"
                        ]
                    ]
                ])
            case ("GET", "/api/v1/usage/dashboard/stats"):
                return (200, ["code": 0, "data": ["today_tokens": 500, "currency": "USD"]])
            case ("GET", "/api/v1/groups/available"):
                return (200, ["code": 0, "data": ["groups": []]])
            default:
                return (404, ["code": 404])
            }
        }

        let coordinator = OPLGatewayCoordinator(
            secretStore: secretStore,
            metadataStore: metadataStore,
            transport: transport,
            homeDirectory: tempHome,
            environment: [:]
        )

        #expect(coordinator.hasReusableLocalOPLSession())
        let state = try await coordinator.reuseLocalOPLSession(
            claimAllGroups: false,
            probeModelsAfterLogin: false
        )
        #expect(state.account?.profile.email == "local-opl@example.org")
        #expect(try secretStore.readSession() == GatewaySession(
            accessToken: "reused-access-v2",
            refreshToken: "opld-refresh-rotated-v2"
        ))

        let lockURL = gatewayDir.appendingPathComponent("account.lock")
        #expect(!FileManager.default.fileExists(atPath: lockURL.path))

        let updatedRaw = try JSONSerialization.jsonObject(with: Data(contentsOf: credsURL)) as? [String: Any]
        #expect(updatedRaw?["refresh_token"] as? String == "opld-refresh-rotated-v2")
        #expect(updatedRaw?["surface_kind"] as? String == "opl_gateway_credentials.v1")
        #expect(updatedRaw?["extra_opld_field"] as? String == "preserved")
        let attrs = try FileManager.default.attributesOfItem(atPath: credsURL.path)
        let perms = (attrs[.posixPermissions] as? NSNumber)?.intValue ?? 0
        #expect((perms & 0o777) == 0o600)
    }

    @Test("Auto-adopt skips quota-limited, CI-named, IP-restricted, and expiring keys")
    func autoAdoptSkipsRestrictedKeys() async throws {
        // Direct predicate checks
        #expect(GatewayManagedKey.hasPositiveQuotaLimit(in: ["quota": .int(0)]) == false)
        #expect(GatewayManagedKey.hasPositiveQuotaLimit(in: ["quota": .double(10.0)]) == true)
        #expect(GatewayManagedKey.hasPositiveQuotaLimit(in: ["rate_limit_1d": .int(5)]) == true)
        #expect(GatewayManagedKey.hasPositiveQuotaLimit(in: ["unlimited_quota": .bool(true), "quota": .int(100)]) == false)
        #expect(GatewayManagedKey.isRestrictedAutomationKeyName("Codex · GitHub Actions CI") == true)
        #expect(GatewayManagedKey.isRestrictedAutomationKeyName("Official Codex") == false)
        #expect(GatewayManagedKey.isRestrictedAutomationKeyName("Primary-CI-Runner") == true)
        #expect(GatewayManagedKey.isRestrictedAutomationKeyName("automation key") == true)
        #expect(GatewayManagedKey.isRestrictedAutomationKeyName("social-media") == false)

        let tempDir = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString, isDirectory: true)
        defer { try? FileManager.default.removeItem(at: tempDir) }
        try FileManager.default.createDirectory(at: tempDir, withIntermediateDirectories: true)

        let quotaKey = SyntheticTestFixture.key("qlimit")
        let ciKey = SyntheticTestFixture.key("ciname")
        let ipKey = SyntheticTestFixture.key("iponly")
        let expKey = SyntheticTestFixture.key("expiry")
        let goodKey = SyntheticTestFixture.key("unlimt")
        let mintedKey = SyntheticTestFixture.key("minted")

        final class KeyListBox: @unchecked Sendable {
            private let lock = NSLock()
            private var value: [[String: Any]]
            init(_ initial: [[String: Any]]) { value = initial }
            func get() -> [[String: Any]] { lock.lock(); defer { lock.unlock() }; return value }
            func set(_ next: [[String: Any]]) { lock.lock(); defer { lock.unlock() }; value = next }
        }
        let listBox = KeyListBox([
            ["id": 10, "name": "Limited Key", "key": quotaKey, "status": "active", "group_id": 3, "quota": 10],
            ["id": 11, "name": "Codex · GitHub Actions CI", "key": ciKey, "status": "active", "group_id": 3, "quota": 0],
            ["id": 12, "name": "Office Key", "key": ipKey, "status": "active", "group_id": 3, "quota": 0, "ip_whitelist": ["203.0.113.10"]],
            ["id": 13, "name": "Temp Key", "key": expKey, "status": "active", "group_id": 3, "quota": 0, "expires_at": "2027-01-01T00:00:00Z"],
            ["id": 14, "name": "Primary Codex", "key": goodKey, "status": "active", "group_id": 3, "quota": 0, "rate_limit_1d": 0]
        ])

        let transport = MockGatewayTransport { request in
            let path = request.url!.path
            switch (request.httpMethod ?? "GET", path) {
            case ("GET", "/api/v1/keys"):
                return (200, ["code": 0, "data": ["keys": listBox.get()]])
            case ("POST", "/api/v1/keys"):
                let body = (try? JSONSerialization.jsonObject(with: request.httpBody ?? Data())) as? [String: Any] ?? [:]
                return (200, [
                    "code": 0,
                    "data": [
                        "id": 99,
                        "name": body["name"] as? String ?? "minted",
                        "key": mintedKey,
                        "status": "active",
                        "group_id": 3,
                        "quota": 0
                    ]
                ])
            default:
                return (404, ["code": 404])
            }
        }

        let secretStore = InMemorySecretStore()
        try secretStore.writeSession(GatewaySession(accessToken: "tok", refreshToken: "ref"))
        let metadataStore = GatewayMetadataStore(fileURL: tempDir.appendingPathComponent("gateway-state.json"))
        try metadataStore.save(GatewayMetadataState(
            hostIdentifier: "workstation",
            availableGroups: [GatewayAvailableGroup(id: "3", slug: "codex", label: "Codex")]
        ))

        let coordinator = OPLGatewayCoordinator(
            secretStore: secretStore,
            metadataStore: metadataStore,
            transport: transport
        )

        // Scenario 1: skips limited/CI/IP/expiring keys and adopts unlimited key #14
        let first = try await coordinator.claimOrCreateGroupKey(groupSlug: "codex", adoptExistingInGroup: true)
        #expect(first.created == false)
        #expect(first.metadata.keyId == "14")
        #expect(try secretStore.readGroupKey("codex") == goodKey)

        // Scenario 2: only restricted/CI keys remain -> mints a fresh host key instead of adopting
        listBox.set([
            ["id": 10, "name": "Limited Key", "key": quotaKey, "status": "active", "group_id": 3, "quota": 10],
            ["id": 11, "name": "Codex · GitHub Actions CI", "key": ciKey, "status": "active", "group_id": 3, "quota": 0]
        ])

        let second = try await coordinator.claimOrCreateGroupKey(groupSlug: "codex", adoptExistingInGroup: true)
        #expect(second.created == true)
        #expect(second.metadata.keyId == "99")
        #expect(try secretStore.readGroupKey("codex") == mintedKey)
    }
}
