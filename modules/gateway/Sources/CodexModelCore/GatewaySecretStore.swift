import Foundation
import Security

public enum GatewaySecretSlot: Hashable, Sendable {
    case sessionAccessToken
    case sessionRefreshToken
    case groupKey(String)

    public func serviceName(prefix: String = "com.onepersonlab.opl-gateway") -> String {
        switch self {
        case .sessionAccessToken, .sessionRefreshToken:
            return "\(prefix).session"
        case .groupKey(let groupSlug):
            return "\(prefix).group.\(groupSlug.lowercased())"
        }
    }

    public var accountName: String {
        switch self {
        case .sessionAccessToken:
            return "access_token"
        case .sessionRefreshToken:
            return "refresh_token"
        case .groupKey:
            return "api_key"
        }
    }
}

public enum GatewaySecretStoreError: LocalizedError, Equatable, Sendable {
    case emptySecret
    case keychainFailure(status: OSStatus)
    case invalidData

    public var errorDescription: String? {
        switch self {
        case .emptySecret:
            return "不能向凭据保险库写入空密钥。"
        case .keychainFailure(let status):
            return "访问 macOS 钥匙串失败（OSStatus \(status)）。"
        case .invalidData:
            return "钥匙串中的凭据格式无效。"
        }
    }
}

public protocol GatewaySecretStore: Sendable {
    func hasSecret(for slot: GatewaySecretSlot) -> Bool
    func readSecret(for slot: GatewaySecretSlot) throws -> String?
    func writeSecret(_ value: String, for slot: GatewaySecretSlot) throws
    func deleteSecret(for slot: GatewaySecretSlot) throws
}

public extension GatewaySecretStore {
    func hasSecret(for slot: GatewaySecretSlot) -> Bool {
        (try? readSecret(for: slot)) != nil
    }

    func hasSession() -> Bool {
        hasSecret(for: .sessionRefreshToken)
    }

    func hasGroupKey(_ groupSlug: String) -> Bool {
        hasSecret(for: .groupKey(groupSlug.lowercased()))
    }

    func readSession() throws -> GatewaySession? {
        let refresh = try readSecret(for: .sessionRefreshToken)
        let access = try readSecret(for: .sessionAccessToken)
        guard let refresh, !refresh.isEmpty else {
            return nil
        }
        return GatewaySession(accessToken: access ?? "", refreshToken: refresh)
    }

    func writeSession(_ session: GatewaySession) throws {
        if !session.accessToken.isEmpty {
            try writeSecret(session.accessToken, for: .sessionAccessToken)
        }
        try writeSecret(session.refreshToken, for: .sessionRefreshToken)
    }

    func clearSession() throws {
        try deleteSecret(for: .sessionAccessToken)
        try deleteSecret(for: .sessionRefreshToken)
    }

    func readGroupKey(_ groupSlug: String) throws -> String? {
        try readSecret(for: .groupKey(groupSlug.lowercased()))
    }

    func writeGroupKey(_ key: String, for groupSlug: String) throws {
        try writeSecret(key, for: .groupKey(groupSlug.lowercased()))
    }

    func deleteGroupKey(_ groupSlug: String) throws {
        try deleteSecret(for: .groupKey(groupSlug.lowercased()))
    }
}

/// Production macOS Keychain secret store using Security.framework.
/// Separates session tokens (`com.onepersonlab.opl-gateway.session`) from protocol-group keys (`com.onepersonlab.opl-gateway.group.<groupId>`).
public struct KeychainSecretStore: GatewaySecretStore {
    public let servicePrefix: String
    public let allowUserInteraction: Bool

    public init(
        servicePrefix: String = "com.onepersonlab.opl-gateway",
        allowUserInteraction: Bool = true
    ) {
        self.servicePrefix = servicePrefix
        self.allowUserInteraction = allowUserInteraction
    }

    /// Suppresses process-wide SecurityAgent Keychain UI prompts during headless operations.
    @available(macOS, deprecated: 10.10)
    public static func disableUserInteractionForCurrentProcess() {
        _ = SecKeychainSetUserInteractionAllowed(false)
    }

    /// Checks whether a Keychain item exists using attribute-only lookup (never decrypts item data or triggers ACL prompts).
    public func hasSecret(for slot: GatewaySecretSlot) -> Bool {
        let query: [String: Any] = [
            kSecClass as String: kSecClassGenericPassword,
            kSecAttrService as String: slot.serviceName(prefix: servicePrefix),
            kSecAttrAccount as String: slot.accountName,
            kSecMatchLimit as String: kSecMatchLimitOne,
            kSecReturnAttributes as String: true
        ]
        let status = SecItemCopyMatching(query as CFDictionary, nil)
        return status == errSecSuccess
    }

    public func readSecret(for slot: GatewaySecretSlot) throws -> String? {
        var query: [String: Any] = [
            kSecClass as String: kSecClassGenericPassword,
            kSecAttrService as String: slot.serviceName(prefix: servicePrefix),
            kSecAttrAccount as String: slot.accountName,
            kSecMatchLimit as String: kSecMatchLimitOne,
            kSecReturnData as String: true
        ]
        if !allowUserInteraction {
            query[kSecUseAuthenticationUI as String] = kSecUseAuthenticationUIFail
        }
        var item: CFTypeRef?
        let status = SecItemCopyMatching(query as CFDictionary, &item)
        if status == errSecItemNotFound {
            return nil
        }
        guard status == errSecSuccess else {
            throw GatewaySecretStoreError.keychainFailure(status: status)
        }
        guard let data = item as? Data,
              let string = String(data: data, encoding: .utf8) else {
            throw GatewaySecretStoreError.invalidData
        }
        let trimmed = string.trimmingCharacters(in: .whitespacesAndNewlines)
        return trimmed.isEmpty ? nil : trimmed
    }

    public func writeSecret(_ value: String, for slot: GatewaySecretSlot) throws {
        let trimmed = value.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty else {
            throw GatewaySecretStoreError.emptySecret
        }
        let encoded = Data(trimmed.utf8)
        let service = slot.serviceName(prefix: servicePrefix)
        let account = slot.accountName

        let matchQuery: [String: Any] = [
            kSecClass as String: kSecClassGenericPassword,
            kSecAttrService as String: service,
            kSecAttrAccount as String: account
        ]
        let attributes: [String: Any] = [
            kSecValueData as String: encoded,
            kSecAttrAccessible as String: kSecAttrAccessibleAfterFirstUnlockThisDeviceOnly
        ]

        let updateStatus = SecItemUpdate(matchQuery as CFDictionary, attributes as CFDictionary)
        if updateStatus == errSecSuccess {
            return
        }
        if updateStatus != errSecItemNotFound {
            throw GatewaySecretStoreError.keychainFailure(status: updateStatus)
        }

        var addQuery = matchQuery
        for (key, val) in attributes {
            addQuery[key] = val
        }
        let addStatus = SecItemAdd(addQuery as CFDictionary, nil)
        guard addStatus == errSecSuccess else {
            throw GatewaySecretStoreError.keychainFailure(status: addStatus)
        }
    }

    public func deleteSecret(for slot: GatewaySecretSlot) throws {
        let query: [String: Any] = [
            kSecClass as String: kSecClassGenericPassword,
            kSecAttrService as String: slot.serviceName(prefix: servicePrefix),
            kSecAttrAccount as String: slot.accountName
        ]
        let status = SecItemDelete(query as CFDictionary)
        if status == errSecSuccess || status == errSecItemNotFound {
            return
        }
        throw GatewaySecretStoreError.keychainFailure(status: status)
    }
}

/// Isolated in-memory secret store for automated tests and dry-run previews.
/// Never touches the real macOS Keychain.
public final class InMemorySecretStore: GatewaySecretStore, @unchecked Sendable {
    private let lock = NSLock()
    private var storage: [GatewaySecretSlot: String]

    public init(initialSecrets: [GatewaySecretSlot: String] = [:]) {
        self.storage = initialSecrets
    }

    public func hasSecret(for slot: GatewaySecretSlot) -> Bool {
        lock.lock()
        defer { lock.unlock() }
        guard let value = storage[slot] else { return false }
        return !value.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
    }

    public func readSecret(for slot: GatewaySecretSlot) throws -> String? {
        lock.lock()
        defer { lock.unlock() }
        return storage[slot]
    }

    public func writeSecret(_ value: String, for slot: GatewaySecretSlot) throws {
        let trimmed = value.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty else {
            throw GatewaySecretStoreError.emptySecret
        }
        lock.lock()
        defer { lock.unlock() }
        storage[slot] = trimmed
    }

    public func deleteSecret(for slot: GatewaySecretSlot) throws {
        lock.lock()
        defer { lock.unlock() }
        storage.removeValue(forKey: slot)
    }

    public func allSlots() -> Set<GatewaySecretSlot> {
        lock.lock()
        defer { lock.unlock() }
        return Set(storage.keys)
    }
}
