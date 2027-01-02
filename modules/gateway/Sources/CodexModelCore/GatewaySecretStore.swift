import Darwin
import Foundation
import LocalAuthentication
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
    case ioFailure(String)

    public var errorDescription: String? {
        switch self {
        case .emptySecret:
            return "不能向凭据保险库写入空密钥。"
        case .keychainFailure(let status):
            return "访问 macOS 钥匙串失败（OSStatus \(status)）。"
        case .invalidData:
            return "钥匙串中的凭据格式无效。"
        case .ioFailure(let detail):
            return "读写本地凭据保险库失败：\(detail)"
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
        allowUserInteraction: Bool = false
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
            let context = LAContext()
            context.interactionNotAllowed = true
            query[kSecUseAuthenticationContext as String] = context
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

/// Unified `0600` local file-backed secret store (`gateway-vault.json`) for single-user trusted macOS hosts.
/// Eliminates legacy multi-item Keychain ACL password prompts across GUI, daemon helpers, CLI binaries, and notarized upgrades,
/// while supporting silent zero-prompt migration from legacy `KeychainSecretStore` items when accessible without UI.
public final class FileBackedGatewaySecretStore: GatewaySecretStore, @unchecked Sendable {
    public static let schemaVersion = "opl_gateway.vault.v1"

    private struct VaultSession: Codable {
        var accessToken: String?
        var refreshToken: String?

        enum CodingKeys: String, CodingKey {
            case accessToken = "access_token"
            case refreshToken = "refresh_token"
        }
    }

    private struct VaultPayload: Codable {
        var schema: String?
        var updatedAt: Date?
        var session: VaultSession?
        var groupKeys: [String: String]?

        enum CodingKeys: String, CodingKey {
            case schema
            case updatedAt = "updated_at"
            case session
            case groupKeys = "group_keys"
        }

        init(
            schema: String? = FileBackedGatewaySecretStore.schemaVersion,
            updatedAt: Date? = Date(),
            session: VaultSession? = nil,
            groupKeys: [String: String]? = [:]
        ) {
            self.schema = schema
            self.updatedAt = updatedAt
            self.session = session
            self.groupKeys = groupKeys
        }
    }

    public let fileURL: URL
    private let legacyFallback: (any GatewaySecretStore)?
    private let lock = NSLock()

    public static func defaultURL(forConfigurationURL configurationURL: URL = AppConfiguration.defaultURL) -> URL {
        configurationURL
            .deletingLastPathComponent()
            .appendingPathComponent("gateway-vault.json")
    }

    public static func defaultStore(
        forConfigurationURL configurationURL: URL = AppConfiguration.defaultURL
    ) -> FileBackedGatewaySecretStore {
        let url = defaultURL(forConfigurationURL: configurationURL)
        let isDefaultLocation = url.standardizedFileURL == defaultURL().standardizedFileURL
        let legacy: (any GatewaySecretStore)? = isDefaultLocation
            ? KeychainSecretStore(allowUserInteraction: false)
            : nil
        return FileBackedGatewaySecretStore(fileURL: url, legacyFallback: legacy)
    }

    public init(
        fileURL: URL = FileBackedGatewaySecretStore.defaultURL(),
        legacyFallback: (any GatewaySecretStore)? = nil
    ) {
        self.fileURL = fileURL
        self.legacyFallback = legacyFallback
    }

    public func hasSecret(for slot: GatewaySecretSlot) -> Bool {
        lock.lock()
        let existsInVault = valueFromVault(loadVaultLocked(), slot: slot) != nil
        lock.unlock()
        if existsInVault {
            return true
        }
        return legacyFallback?.hasSecret(for: slot) ?? false
    }

    public func readSecret(for slot: GatewaySecretSlot) throws -> String? {
        lock.lock()
        defer { lock.unlock() }
        if let value = valueFromVault(loadVaultLocked(), slot: slot) {
            return value
        }
        guard let legacyFallback else {
            return nil
        }
        let migrated: String?
        do {
            migrated = try legacyFallback.readSecret(for: slot)
        } catch {
            return nil
        }
        guard let trimmed = migrated?.trimmingCharacters(in: .whitespacesAndNewlines), !trimmed.isEmpty else {
            return nil
        }
        try? saveSlotLocked(trimmed, for: slot)
        try? legacyFallback.deleteSecret(for: slot)
        return trimmed
    }

    public func writeSecret(_ value: String, for slot: GatewaySecretSlot) throws {
        let trimmed = value.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty else {
            throw GatewaySecretStoreError.emptySecret
        }
        lock.lock()
        defer { lock.unlock() }
        try saveSlotLocked(trimmed, for: slot)
        try? legacyFallback?.deleteSecret(for: slot)
    }

    public func deleteSecret(for slot: GatewaySecretSlot) throws {
        lock.lock()
        defer { lock.unlock() }
        var vault = loadVaultLocked()
        if removeSlotLocked(slot, from: &vault) {
            try writeVaultLocked(vault)
        }
        try? legacyFallback?.deleteSecret(for: slot)
    }

    // MARK: - Private Vault Storage Helpers

    private func loadVaultLocked() -> VaultPayload {
        guard FileManager.default.fileExists(atPath: fileURL.path),
              let data = try? Data(contentsOf: fileURL) else {
            return VaultPayload()
        }
        let decoder = JSONDecoder()
        decoder.dateDecodingStrategy = .iso8601
        if let decoded = try? decoder.decode(VaultPayload.self, from: data) {
            return decoded
        }
        return VaultPayload()
    }

    private func writeVaultLocked(_ vault: VaultPayload) throws {
        var next = vault
        next.schema = Self.schemaVersion
        next.updatedAt = Date()

        let directory = fileURL.deletingLastPathComponent()
        do {
            try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        } catch {
            throw GatewaySecretStoreError.ioFailure(error.localizedDescription)
        }

        let encoder = JSONEncoder()
        encoder.outputFormatting = [.prettyPrinted, .sortedKeys, .withoutEscapingSlashes]
        encoder.dateEncodingStrategy = .iso8601
        let data: Data
        do {
            data = try encoder.encode(next) + Data([0x0A])
        } catch {
            throw GatewaySecretStoreError.ioFailure(error.localizedDescription)
        }

        let tmpURL = directory.appendingPathComponent(".gateway-vault.\(UUID().uuidString).tmp")
        guard FileManager.default.createFile(
            atPath: tmpURL.path,
            contents: data,
            attributes: [.posixPermissions: 0o600]
        ) else {
            throw GatewaySecretStoreError.ioFailure("无法创建临时凭据文件")
        }
        if Darwin.rename(tmpURL.path, fileURL.path) != 0 {
            let reason = String(cString: strerror(errno))
            try? FileManager.default.removeItem(at: tmpURL)
            throw GatewaySecretStoreError.ioFailure(reason)
        }
        do {
            try FileManager.default.setAttributes([.posixPermissions: 0o600], ofItemAtPath: fileURL.path)
        } catch {
            throw GatewaySecretStoreError.ioFailure(error.localizedDescription)
        }
    }

    private func valueFromVault(_ vault: VaultPayload, slot: GatewaySecretSlot) -> String? {
        let raw: String?
        switch slot {
        case .sessionAccessToken:
            raw = vault.session?.accessToken
        case .sessionRefreshToken:
            raw = vault.session?.refreshToken
        case .groupKey(let groupSlug):
            raw = vault.groupKeys?[groupSlug.lowercased()]
        }
        guard let trimmed = raw?.trimmingCharacters(in: .whitespacesAndNewlines), !trimmed.isEmpty else {
            return nil
        }
        return trimmed
    }

    private func saveSlotLocked(_ value: String, for slot: GatewaySecretSlot) throws {
        var vault = loadVaultLocked()
        switch slot {
        case .sessionAccessToken:
            var session = vault.session ?? VaultSession()
            session.accessToken = value
            vault.session = session
        case .sessionRefreshToken:
            var session = vault.session ?? VaultSession()
            session.refreshToken = value
            vault.session = session
        case .groupKey(let groupSlug):
            var keys = vault.groupKeys ?? [:]
            keys[groupSlug.lowercased()] = value
            vault.groupKeys = keys
        }
        try writeVaultLocked(vault)
    }

    private func removeSlotLocked(_ slot: GatewaySecretSlot, from vault: inout VaultPayload) -> Bool {
        switch slot {
        case .sessionAccessToken:
            guard var session = vault.session, session.accessToken != nil else { return false }
            session.accessToken = nil
            vault.session = (session.accessToken == nil && session.refreshToken == nil) ? nil : session
            return true
        case .sessionRefreshToken:
            guard var session = vault.session, session.refreshToken != nil else { return false }
            session.refreshToken = nil
            vault.session = (session.accessToken == nil && session.refreshToken == nil) ? nil : session
            return true
        case .groupKey(let groupSlug):
            let lower = groupSlug.lowercased()
            guard var keys = vault.groupKeys, keys.removeValue(forKey: lower) != nil else { return false }
            vault.groupKeys = keys
            return true
        }
    }
}
