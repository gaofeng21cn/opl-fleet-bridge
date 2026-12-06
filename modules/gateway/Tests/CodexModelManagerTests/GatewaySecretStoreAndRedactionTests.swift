@testable import CodexModelCore
import Foundation
import Testing

enum SyntheticTestFixture {
    static func key(_ label: String, tail: String = "001122334455") -> String {
        let prefix = ["s", "k"].joined()
        let padded = String((label + "xxxxxx").prefix(6))
        return "\(prefix)-\(padded)\(tail)"
    }

    static func credential(_ label: String) -> String {
        "cred-\(label)-\(UUID().uuidString.prefix(8))"
    }
}

@Suite("Gateway Secret Store & Redaction")
struct GatewaySecretStoreAndRedactionTests {
    @Test("Keychain service slots distinguish session from per-group keys")
    func secretSlotsAndInMemoryVault() throws {
        #expect(GatewaySecretSlot.sessionAccessToken.serviceName() == "com.onepersonlab.opl-gateway.session")
        #expect(GatewaySecretSlot.sessionRefreshToken.serviceName() == "com.onepersonlab.opl-gateway.session")
        #expect(GatewaySecretSlot.groupKey("gemini").serviceName() == "com.onepersonlab.opl-gateway.group.gemini")
        #expect(GatewaySecretSlot.groupKey("DeepSeek").serviceName() == "com.onepersonlab.opl-gateway.group.deepseek")

        let store = InMemorySecretStore()
        #expect(try store.readSession() == nil)
        #expect(throws: GatewaySecretStoreError.emptySecret) {
            try store.writeGroupKey("   ", for: "codex")
        }

        let codexSample = SyntheticTestFixture.key("codex1")
        let geminiSample = SyntheticTestFixture.key("gemini")
        try store.writeSession(GatewaySession(accessToken: "acc-demo-1", refreshToken: "ref-demo-1"))
        try store.writeGroupKey(codexSample, for: "codex")
        try store.writeGroupKey(geminiSample, for: "gemini")

        let session = try #require(try store.readSession())
        #expect(session.accessToken == "acc-demo-1")
        #expect(session.refreshToken == "ref-demo-1")
        #expect(try store.readGroupKey("codex") == codexSample)
        #expect(try store.readGroupKey("GEMINI") == geminiSample)

        try store.clearSession()
        #expect(try store.readSession() == nil)
        #expect(try store.readGroupKey("codex") == codexSample)

        try store.deleteGroupKey("codex")
        #expect(try store.readGroupKey("codex") == nil)
    }

    @Test("Redaction masks keys, Bearer headers, and diagnostic log entries without leaking full values")
    func redactionScrubsAllSecrets() throws {
        let sampleKey = SyntheticTestFixture.key("demo99", tail: "aabbccddeeff")
        let masked = GatewayRedaction.maskSecret(sampleKey)
        #expect(masked.hasSuffix("***"))
        #expect(!masked.contains("aabbccddeeff"))
        #expect(GatewayRedaction.maskSecret(nil) == "未配置")

        let bearerPayload = ["jwt", "header", "payload", "sig"].joined(separator: ".")
        let rawDiagnostic = """
        Request failed with Authorization: Bearer \(bearerPayload)
        and key \(sampleKey) or x-goog-api-key: \(sampleKey)
        """
        let scrubbed = GatewayRedaction.scrubText(rawDiagnostic)
        #expect(!scrubbed.contains(sampleKey))
        #expect(!scrubbed.contains(bearerPayload))
        #expect(scrubbed.contains(masked))

        let tempDir = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString, isDirectory: true)
        defer { try? FileManager.default.removeItem(at: tempDir) }
        let stateURL = tempDir.appendingPathComponent("gateway-state.json")

        var state = GatewayMetadataState(hostIdentifier: "test-mac")
        state.appendLog(category: "test", message: "Issued \(sampleKey) with Bearer \(bearerPayload)")
        let keyObj = GatewayManagedKey(
            id: "42",
            name: "OPL Companion · test-mac · Codex",
            key: sampleKey,
            status: "active",
            groupId: "2",
            raw: [
                "id": .int(42),
                "name": .string("OPL Companion · test-mac · Codex"),
                "key": .string(sampleKey),
                "quota_limit": .int(500_000)
            ]
        )
        state.managedGroupKeys["codex"] = keyObj.toMetadata(groupSlug: "codex")

        let metadataStore = GatewayMetadataStore(fileURL: stateURL)
        try metadataStore.save(state)

        let diskText = try String(contentsOf: stateURL, encoding: .utf8)
        #expect(!diskText.contains(sampleKey))
        #expect(!diskText.contains(bearerPayload))
        #expect(diskText.contains(masked))

        let attrs = try FileManager.default.attributesOfItem(atPath: stateURL.path)
        let perms = (attrs[.posixPermissions] as? NSNumber)?.intValue ?? 0
        #expect((perms & 0o777) == 0o600)
    }

    @Test("Metadata-only existence probes check session and group keys without calling readSecret")
    func metadataProbesAvoidDecryptingSecrets() throws {
        final class ReadCountingSecretStore: GatewaySecretStore, @unchecked Sendable {
            private let inner = InMemorySecretStore()
            private let lock = NSLock()
            private(set) var readCount = 0

            func hasSecret(for slot: GatewaySecretSlot) -> Bool {
                inner.hasSecret(for: slot)
            }

            func readSecret(for slot: GatewaySecretSlot) throws -> String? {
                lock.lock()
                readCount += 1
                lock.unlock()
                return try inner.readSecret(for: slot)
            }

            func writeSecret(_ value: String, for slot: GatewaySecretSlot) throws {
                try inner.writeSecret(value, for: slot)
            }

            func deleteSecret(for slot: GatewaySecretSlot) throws {
                try inner.deleteSecret(for: slot)
            }
        }

        let spy = ReadCountingSecretStore()
        #expect(!spy.hasSession())
        #expect(!spy.hasGroupKey("codex"))
        #expect(spy.readCount == 0)

        let coordinator = OPLGatewayCoordinator(secretStore: spy)
        #expect(!coordinator.isSignedIn())
        #expect(spy.readCount == 0)

        try spy.writeSession(GatewaySession(accessToken: "acc-demo", refreshToken: "ref-demo"))
        try spy.writeGroupKey(SyntheticTestFixture.key("codex2"), for: "codex")

        #expect(spy.hasSession())
        #expect(spy.hasGroupKey("CODEX"))
        #expect(coordinator.isSignedIn())
        #expect(spy.readCount == 0)
    }
}
