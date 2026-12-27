import Foundation

/// Arbitrary JSON value tree used to preserve unknown server fields during key updates and forward-compatible decoding.
public enum JSONValue: Codable, Equatable, Sendable {
    case string(String)
    case int(Int64)
    case double(Double)
    case bool(Bool)
    case object([String: JSONValue])
    case array([JSONValue])
    case null

    public init(from decoder: Decoder) throws {
        let container = try decoder.singleValueContainer()
        if container.decodeNil() {
            self = .null
        } else if let boolVal = try? container.decode(Bool.self) {
            self = .bool(boolVal)
        } else if let intVal = try? container.decode(Int64.self) {
            self = .int(intVal)
        } else if let doubleVal = try? container.decode(Double.self) {
            self = .double(doubleVal)
        } else if let stringVal = try? container.decode(String.self) {
            self = .string(stringVal)
        } else if let objectVal = try? container.decode([String: JSONValue].self) {
            self = .object(objectVal)
        } else if let arrayVal = try? container.decode([JSONValue].self) {
            self = .array(arrayVal)
        } else {
            throw DecodingError.dataCorruptedError(in: container, debugDescription: "Unsupported JSONValue")
        }
    }

    public func encode(to encoder: Encoder) throws {
        var container = encoder.singleValueContainer()
        switch self {
        case .string(let v): try container.encode(v)
        case .int(let v): try container.encode(v)
        case .double(let v): try container.encode(v)
        case .bool(let v): try container.encode(v)
        case .object(let v): try container.encode(v)
        case .array(let v): try container.encode(v)
        case .null: try container.encodeNil()
        }
    }

    public var stringValue: String? {
        guard case .string(let v) = self else { return nil }
        let trimmed = v.trimmingCharacters(in: .whitespacesAndNewlines)
        return trimmed.isEmpty ? nil : trimmed
    }

    public var identifierValue: String? {
        switch self {
        case .string(let v):
            let trimmed = v.trimmingCharacters(in: .whitespacesAndNewlines)
            return trimmed.isEmpty ? nil : trimmed
        case .int(let v):
            return String(v)
        case .double(let v) where v.isFinite && floor(v) == v:
            return String(Int64(v))
        default:
            return nil
        }
    }

    public var doubleValue: Double? {
        switch self {
        case .int(let v): return Double(v)
        case .double(let v) where v.isFinite: return v
        case .string(let v):
            let trimmed = v.trimmingCharacters(in: .whitespacesAndNewlines)
            if let parsed = Double(trimmed), parsed.isFinite { return parsed }
            return nil
        default:
            return nil
        }
    }

    public var int64Value: Int64? {
        switch self {
        case .int(let v): return v
        case .double(let v) where v.isFinite: return Int64(v)
        case .string(let v):
            return Int64(v.trimmingCharacters(in: .whitespacesAndNewlines))
        default:
            return nil
        }
    }

    public var boolValue: Bool? {
        guard case .bool(let v) = self else { return nil }
        return v
    }

    public var objectValue: [String: JSONValue]? {
        guard case .object(let v) = self else { return nil }
        return v
    }

    public var arrayValue: [JSONValue]? {
        guard case .array(let v) = self else { return nil }
        return v
    }

    public func toFoundationObject() -> Any {
        switch self {
        case .string(let v): return v
        case .int(let v): return NSNumber(value: v)
        case .double(let v): return NSNumber(value: v)
        case .bool(let v): return NSNumber(value: v)
        case .object(let dict): return dict.mapValues { $0.toFoundationObject() }
        case .array(let list): return list.map { $0.toFoundationObject() }
        case .null: return NSNull()
        }
    }
}

public enum GatewayModelDiscoveryKind: String, Codable, Equatable, Sendable {
    case openAICompatible
    case geminiNative
}

public struct GatewayGroupDescriptor: Equatable, Sendable, Identifiable {
    public let slug: String
    public let displayName: String
    public let keyLabel: String
    public let aliases: [String]
    public let discoveryKind: GatewayModelDiscoveryKind
    public let defaultModels: [String]

    public var id: String { slug }

    public init(
        slug: String,
        displayName: String,
        keyLabel: String,
        aliases: [String] = [],
        discoveryKind: GatewayModelDiscoveryKind = .openAICompatible,
        defaultModels: [String] = []
    ) {
        self.slug = slug
        self.displayName = displayName
        self.keyLabel = keyLabel
        self.aliases = aliases
        self.discoveryKind = discoveryKind
        self.defaultModels = defaultModels
    }
}

public enum GatewayGroupCatalog {
    public static let knownGroups: [GatewayGroupDescriptor] = [
        GatewayGroupDescriptor(
            slug: "deepseek",
            displayName: "DeepSeek",
            keyLabel: "DeepSeek",
            aliases: ["deepseek"],
            discoveryKind: .openAICompatible,
            defaultModels: ["deepseek-flash"]
        ),
        GatewayGroupDescriptor(
            slug: "codex",
            displayName: "Codex (OpenAI 协议)",
            keyLabel: "Codex",
            aliases: ["codex", "openai 协议", "openai protocol", "openai"],
            discoveryKind: .openAICompatible,
            defaultModels: ["gpt-6.2-sol", "gpt-6.2-astra", "gpt-6-luna"]
        ),
        GatewayGroupDescriptor(
            slug: "claude",
            displayName: "Claude",
            keyLabel: "Claude",
            aliases: ["claude", "anthropic"],
            discoveryKind: .openAICompatible,
            defaultModels: ["claude-opus-5-5", "claude-fable-5-2"]
        ),
        GatewayGroupDescriptor(
            slug: "gemini",
            displayName: "Gemini",
            keyLabel: "Gemini",
            aliases: ["gemini", "google", "antigravity"],
            discoveryKind: .geminiNative,
            defaultModels: ["gemini-4-neon"]
        ),
        GatewayGroupDescriptor(
            slug: "grok",
            displayName: "Grok",
            keyLabel: "Grok",
            aliases: ["grok", "xai"],
            discoveryKind: .openAICompatible,
            defaultModels: ["grok-4.7"]
        ),
        GatewayGroupDescriptor(
            slug: "aws",
            displayName: "AWS",
            keyLabel: "AWS",
            aliases: ["aws", "bedrock"],
            discoveryKind: .openAICompatible,
            defaultModels: ["claude-opus-5-5"]
        ),
        GatewayGroupDescriptor(
            slug: "kiro",
            displayName: "Kiro",
            keyLabel: "Kiro",
            aliases: ["kiro"],
            discoveryKind: .openAICompatible,
            defaultModels: ["claude-opus-5-5"]
        )
    ]

    public static func descriptor(forSlugOrLabel raw: String) -> GatewayGroupDescriptor {
        let normalized = raw.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
        if let match = knownGroups.first(where: { group in
            group.slug == normalized
                || group.displayName.lowercased() == normalized
                || group.keyLabel.lowercased() == normalized
                || group.aliases.contains(where: { $0.lowercased() == normalized })
        }) {
            return match
        }
        // Forward-compatible descriptor for any newly introduced upstream Gateway group.
        let safeSlug = normalized.replacingOccurrences(
            of: #"[^a-z0-9_-]"#,
            with: "-",
            options: .regularExpression
        ).trimmingCharacters(in: CharacterSet(charactersIn: "-_"))
        let resolvedSlug = safeSlug.isEmpty ? "group-\(abs(raw.hashValue))" : safeSlug
        let cleanLabel = raw.trimmingCharacters(in: .whitespacesAndNewlines)
        return GatewayGroupDescriptor(
            slug: resolvedSlug,
            displayName: cleanLabel.isEmpty ? resolvedSlug : cleanLabel,
            keyLabel: cleanLabel.isEmpty ? resolvedSlug : cleanLabel,
            aliases: [],
            discoveryKind: .openAICompatible,
            defaultModels: []
        )
    }

    public static func affectedTargets(forGroupSlug groupSlug: String) -> [AgentTargetID] {
        switch groupSlug.lowercased() {
        case "gemini":
            return [.crommaCode, .agy]
        case "deepseek":
            return [.deepSeekHarness, .crommaCode]
        case "codex":
            return [.codex]
        case "claude":
            return [.claudeCode]
        default:
            return []
        }
    }
}

public struct GatewaySession: Equatable, Sendable {
    public let accessToken: String
    public let refreshToken: String

    public init(accessToken: String, refreshToken: String) {
        self.accessToken = accessToken
        self.refreshToken = refreshToken
    }
}

public struct GatewayProfile: Codable, Equatable, Sendable {
    public var userId: String?
    public var displayName: String?
    public var email: String?
    public var status: String
    public var balanceAmount: Double?
    public var balanceCurrency: String

    public init(
        userId: String?,
        displayName: String?,
        email: String?,
        status: String = "active",
        balanceAmount: Double? = nil,
        balanceCurrency: String = "USD"
    ) {
        self.userId = userId
        self.displayName = displayName
        self.email = email
        self.status = status
        self.balanceAmount = balanceAmount
        self.balanceCurrency = balanceCurrency
    }
}

public struct GatewayUsage: Codable, Equatable, Sendable {
    public var todayTokens: Int64?
    public var totalTokens: Int64?
    public var todayCost: Double?
    public var totalCost: Double?
    public var currency: String

    public init(
        todayTokens: Int64? = nil,
        totalTokens: Int64? = nil,
        todayCost: Double? = nil,
        totalCost: Double? = nil,
        currency: String = "USD"
    ) {
        self.todayTokens = todayTokens
        self.totalTokens = totalTokens
        self.todayCost = todayCost
        self.totalCost = totalCost
        self.currency = currency
    }
}

public struct GatewayAvailableGroup: Codable, Equatable, Sendable, Identifiable {
    public var id: String
    public var slug: String
    public var label: String
    public var rateMultiplier: Double?
    public var raw: [String: JSONValue]?

    public init(
        id: String,
        slug: String,
        label: String,
        rateMultiplier: Double? = nil,
        raw: [String: JSONValue]? = nil
    ) {
        self.id = id
        self.slug = slug
        self.label = label
        self.rateMultiplier = rateMultiplier
        self.raw = raw
    }
}

/// In-memory representation of a Gateway key returned by `/api/v1/keys`.
/// Never persisted directly to JSON on disk because `key` holds the raw secret.
public struct GatewayManagedKey: Equatable, Sendable {
    public let id: String
    public let name: String
    public let key: String
    public let status: String
    public let groupId: String?
    public let raw: [String: JSONValue]

    public init(
        id: String,
        name: String,
        key: String,
        status: String,
        groupId: String?,
        raw: [String: JSONValue]
    ) {
        self.id = id
        self.name = name
        self.key = key
        self.status = status
        self.groupId = groupId
        self.raw = raw
    }

    public var hasQuotaLimit: Bool {
        Self.hasPositiveQuotaLimit(in: raw)
    }

    public var isEligibleForGroupAdoption: Bool {
        status.lowercased() == "active"
            && !hasQuotaLimit
            && !Self.isRestrictedAutomationKeyName(name)
            && !Self.hasNonEmptyIPRestriction(in: raw)
            && !Self.hasExplicitExpiration(in: raw)
    }

    public static func hasPositiveQuotaLimit(in attributes: [String: JSONValue]?) -> Bool {
        guard let attributes else { return false }
        let windowRateKeys = [
            "rate_limit_5h", "rate_limit_1d", "rate_limit_7d",
            "rateLimit5h", "rateLimit1d", "rateLimit7d"
        ]
        for key in windowRateKeys {
            if let value = attributes[key]?.doubleValue, value > 0 {
                return true
            }
        }
        if attributes["unlimited_quota"]?.boolValue == true
            || attributes["unlimitedQuota"]?.boolValue == true {
            return false
        }
        let hardQuotaKeys = [
            "quota", "quota_limit", "quotaLimit",
            "remain_quota", "remainQuota"
        ]
        for key in hardQuotaKeys {
            if let value = attributes[key]?.doubleValue, value > 0 {
                return true
            }
        }
        return false
    }

    public static func isRestrictedAutomationKeyName(_ name: String) -> Bool {
        let lower = name.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
        guard !lower.isEmpty else { return false }
        let pattern = #"(?:^|[^a-z0-9])(ci|ci/cd|cicd|github[\s_-]*actions|gitlab[\s_-]*ci|actions[\s_-]*runner|automation)(?:$|[^a-z0-9])"#
        return lower.range(of: pattern, options: .regularExpression) != nil
    }

    public static func hasNonEmptyIPRestriction(in attributes: [String: JSONValue]?) -> Bool {
        guard let attributes else { return false }
        for key in ["ip_whitelist", "ipWhitelist"] {
            guard let val = attributes[key] else { continue }
            if let list = val.arrayValue, !list.isEmpty {
                return true
            }
            if let str = val.stringValue, !str.isEmpty {
                return true
            }
        }
        return false
    }

    public static func hasExplicitExpiration(in attributes: [String: JSONValue]?) -> Bool {
        guard let attributes else { return false }
        for key in ["expires_at", "expiresAt"] {
            guard let val = attributes[key], val != .null else { continue }
            if let str = val.stringValue, !str.isEmpty {
                return true
            }
            if let num = val.doubleValue, num > 0 {
                return true
            }
        }
        return false
    }

    public func toMetadata(groupSlug: String, now: Date = Date()) -> GatewayManagedKeyMetadata {
        var sanitizedRaw = raw
        sanitizedRaw.removeValue(forKey: "key")
        sanitizedRaw.removeValue(forKey: "api_key")
        sanitizedRaw.removeValue(forKey: "apiKey")
        sanitizedRaw.removeValue(forKey: "token")
        sanitizedRaw.removeValue(forKey: "secret")
        return GatewayManagedKeyMetadata(
            keyId: id,
            name: name,
            groupId: groupId,
            groupSlug: groupSlug,
            status: status,
            maskedKey: GatewayRedaction.maskSecret(key),
            keyFingerprint: GatewayRedaction.fingerprint(key),
            preservedAttributes: sanitizedRaw,
            updatedAt: now
        )
    }
}

/// Non-sensitive key metadata persisted in `gateway-state.json`.
public struct GatewayManagedKeyMetadata: Codable, Equatable, Sendable {
    public var keyId: String
    public var name: String
    public var groupId: String?
    public var groupSlug: String
    public var status: String
    public var maskedKey: String
    public var keyFingerprint: String
    public var preservedAttributes: [String: JSONValue]?
    public var updatedAt: Date

    public init(
        keyId: String,
        name: String,
        groupId: String?,
        groupSlug: String,
        status: String,
        maskedKey: String,
        keyFingerprint: String,
        preservedAttributes: [String: JSONValue]? = nil,
        updatedAt: Date = Date()
    ) {
        self.keyId = keyId
        self.name = name
        self.groupId = groupId
        self.groupSlug = groupSlug
        self.status = status
        self.maskedKey = maskedKey
        self.keyFingerprint = keyFingerprint
        self.preservedAttributes = preservedAttributes
        self.updatedAt = updatedAt
    }
}

public struct GatewayGroupModelCache: Codable, Equatable, Sendable {
    public var groupSlug: String
    public var modelIDs: [String]
    public var probedAt: Date
    public var endpoint: String
    public var lastError: String?

    public init(
        groupSlug: String,
        modelIDs: [String],
        probedAt: Date = Date(),
        endpoint: String,
        lastError: String? = nil
    ) {
        self.groupSlug = groupSlug
        self.modelIDs = modelIDs
        self.probedAt = probedAt
        self.endpoint = endpoint
        self.lastError = lastError
    }
}

/// Structured diff emitted when upstream Gateway model availability changes relative to local cache.
public struct GatewayModelWhitelistDiff: Codable, Equatable, Sendable, Identifiable {
    public var id: String { groupSlug }
    public var groupSlug: String
    public var groupDisplayName: String
    public var addedModels: [String]
    public var removedModels: [String]
    public var previousModels: [String]
    public var currentModels: [String]
    public var affectedTargets: [AgentTargetID]
    public var detectedAt: Date

    public init(
        groupSlug: String,
        groupDisplayName: String,
        addedModels: [String],
        removedModels: [String],
        previousModels: [String],
        currentModels: [String],
        affectedTargets: [AgentTargetID],
        detectedAt: Date = Date()
    ) {
        self.groupSlug = groupSlug
        self.groupDisplayName = groupDisplayName
        self.addedModels = addedModels
        self.removedModels = removedModels
        self.previousModels = previousModels
        self.currentModels = currentModels
        self.affectedTargets = affectedTargets
        self.detectedAt = detectedAt
    }

    public var hasChanges: Bool {
        !addedModels.isEmpty || !removedModels.isEmpty
    }

    public var summaryText: String {
        var parts: [String] = []
        if !addedModels.isEmpty {
            parts.append("+\(addedModels.joined(separator: ", "))")
        }
        if !removedModels.isEmpty {
            parts.append("-\(removedModels.joined(separator: ", "))")
        }
        return "\(groupDisplayName): \(parts.joined(separator: " / "))"
    }
}

public struct GatewayAccountSummary: Codable, Equatable, Sendable {
    public var profile: GatewayProfile
    public var usage: GatewayUsage?
    public var updatedAt: Date

    public init(profile: GatewayProfile, usage: GatewayUsage? = nil, updatedAt: Date = Date()) {
        self.profile = profile
        self.usage = usage
        self.updatedAt = updatedAt
    }
}

public enum AgentTargetID: String, Codable, CaseIterable, Identifiable, Sendable {
    case codex = "codex"
    case claudeCode = "claude"
    case deepSeekHarness = "dsh"
    case crommaCode = "crommacode"
    case agy = "agy"

    public var id: String { rawValue }

    public var displayName: String {
        switch self {
        case .codex: return "Codex CLI"
        case .claudeCode: return "Claude Code"
        case .deepSeekHarness: return "DeepSeek Harness"
        case .crommaCode: return "CrommaCode"
        case .agy: return "Antigravity (AGY)"
        }
    }

    public var requiredGroupSlug: String {
        switch self {
        case .codex: return "codex"
        case .claudeCode: return "claude"
        case .deepSeekHarness: return "deepseek"
        case .crommaCode: return "gemini"
        case .agy: return "gemini"
        }
    }

    public var requiredGroupSlugs: [String] {
        switch self {
        case .codex: return ["codex"]
        case .claudeCode: return ["claude"]
        case .deepSeekHarness: return ["deepseek"]
        case .crommaCode: return ["gemini", "deepseek"]
        case .agy: return ["gemini"]
        }
    }

    public var requiredGroupDisplayName: String {
        requiredGroupSlugs
            .map { GatewayGroupCatalog.descriptor(forSlugOrLabel: $0).keyLabel }
            .joined(separator: " · ")
    }

    public static func parse(_ raw: String) -> AgentTargetID? {
        switch raw.trimmingCharacters(in: .whitespacesAndNewlines).lowercased() {
        case "codex", "codex-cli":
            return .codex
        case "claude", "claude-code", "claudecode":
            return .claudeCode
        case "dsh", "deepseek", "deepseek-harness", "deepseekharness":
            return .deepSeekHarness
        case "crommacode", "cromma-code", "cromma":
            return .crommaCode
        case "agy", "antigravity":
            return .agy
        default:
            return nil
        }
    }
}

public struct AgentTargetPreference: Codable, Equatable, Sendable {
    public var enabled: Bool
    public var lastAppliedAt: Date?
    public var lastBackupBatchID: String?
    public var lastVerifiedAt: Date?
    public var lastVerificationOK: Bool?
    public var lastVerificationSummary: String?
    public var lastLatencyMs: Int?

    public init(
        enabled: Bool = true,
        lastAppliedAt: Date? = nil,
        lastBackupBatchID: String? = nil,
        lastVerifiedAt: Date? = nil,
        lastVerificationOK: Bool? = nil,
        lastVerificationSummary: String? = nil,
        lastLatencyMs: Int? = nil
    ) {
        self.enabled = enabled
        self.lastAppliedAt = lastAppliedAt
        self.lastBackupBatchID = lastBackupBatchID
        self.lastVerifiedAt = lastVerifiedAt
        self.lastVerificationOK = lastVerificationOK
        self.lastVerificationSummary = lastVerificationSummary
        self.lastLatencyMs = lastLatencyMs
    }
}

public struct GatewayDiagnosticLogEntry: Codable, Equatable, Sendable, Identifiable {
    public var id: UUID
    public var timestamp: Date
    public var category: String
    public var level: String
    public var message: String

    public init(
        id: UUID = UUID(),
        timestamp: Date = Date(),
        category: String,
        level: String = "info",
        message: String
    ) {
        self.id = id
        self.timestamp = timestamp
        self.category = category
        self.level = level
        self.message = GatewayRedaction.scrubText(message)
    }
}

/// Non-sensitive state persisted to `~/Library/Application Support/CodexModelManager/gateway-state.json`
/// (or adjacent to `--config` in isolated test / headless runs).
public struct GatewayMetadataState: Codable, Equatable, Sendable {
    public static let currentSchema = "opl_gateway.state.v1"
    public static let defaultControlBaseURL = "https://gateway.medopl.com/api/v1"
    public static let defaultInferenceOrigin = "https://gateway.medopl.com"

    public var schema: String
    public var controlBaseURL: String
    public var inferenceOrigin: String
    public var hostIdentifier: String
    public var account: GatewayAccountSummary?
    public var availableGroups: [GatewayAvailableGroup]
    public var managedGroupKeys: [String: GatewayManagedKeyMetadata]
    public var modelCache: [String: GatewayGroupModelCache]
    public var pendingModelChanges: [GatewayModelWhitelistDiff]
    public var agentPreferences: [String: AgentTargetPreference]
    public var diagnosticLogs: [GatewayDiagnosticLogEntry]

    public init(
        schema: String = Self.currentSchema,
        controlBaseURL: String = Self.defaultControlBaseURL,
        inferenceOrigin: String = Self.defaultInferenceOrigin,
        hostIdentifier: String = GatewayHostIdentity.defaultHostLabel(),
        account: GatewayAccountSummary? = nil,
        availableGroups: [GatewayAvailableGroup] = [],
        managedGroupKeys: [String: GatewayManagedKeyMetadata] = [:],
        modelCache: [String: GatewayGroupModelCache] = [:],
        pendingModelChanges: [GatewayModelWhitelistDiff] = [],
        agentPreferences: [String: AgentTargetPreference] = [:],
        diagnosticLogs: [GatewayDiagnosticLogEntry] = []
    ) {
        self.schema = schema
        self.controlBaseURL = controlBaseURL
        self.inferenceOrigin = inferenceOrigin
        self.hostIdentifier = hostIdentifier
        self.account = account
        self.availableGroups = availableGroups
        self.managedGroupKeys = managedGroupKeys
        self.modelCache = modelCache
        self.pendingModelChanges = pendingModelChanges
        self.agentPreferences = agentPreferences
        self.diagnosticLogs = diagnosticLogs
    }

    public static func defaultURL(forConfigurationURL configurationURL: URL = AppConfiguration.defaultURL) -> URL {
        configurationURL
            .deletingLastPathComponent()
            .appendingPathComponent("gateway-state.json")
    }

    public func effectiveModels(forGroupSlug slug: String) -> [String] {
        let lower = slug.lowercased()
        if let cached = modelCache[lower]?.modelIDs, !cached.isEmpty {
            return cached
        }
        return GatewayGroupCatalog.descriptor(forSlugOrLabel: lower).defaultModels
    }

    public func isAgentEnabled(_ target: AgentTargetID) -> Bool {
        agentPreferences[target.rawValue]?.enabled ?? true
    }

    public mutating func setAgentEnabled(_ enabled: Bool, for target: AgentTargetID) {
        var pref = agentPreferences[target.rawValue] ?? AgentTargetPreference()
        pref.enabled = enabled
        agentPreferences[target.rawValue] = pref
    }

    public mutating func appendLog(category: String, level: String = "info", message: String) {
        let entry = GatewayDiagnosticLogEntry(category: category, level: level, message: message)
        diagnosticLogs.insert(entry, at: 0)
        if diagnosticLogs.count > 200 {
            diagnosticLogs = Array(diagnosticLogs.prefix(200))
        }
    }
}

public struct GatewayMetadataStore: Sendable {
    public let fileURL: URL

    public init(fileURL: URL = GatewayMetadataState.defaultURL()) {
        self.fileURL = fileURL
    }

    public func load() -> GatewayMetadataState {
        guard FileManager.default.fileExists(atPath: fileURL.path),
              let data = try? Data(contentsOf: fileURL) else {
            return GatewayMetadataState()
        }
        let decoder = JSONDecoder()
        decoder.dateDecodingStrategy = .iso8601
        if let decoded = try? decoder.decode(GatewayMetadataState.self, from: data) {
            return decoded
        }
        return GatewayMetadataState()
    }

    public func save(_ state: GatewayMetadataState) throws {
        let directory = fileURL.deletingLastPathComponent()
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        let encoder = JSONEncoder()
        encoder.outputFormatting = [.prettyPrinted, .sortedKeys, .withoutEscapingSlashes]
        encoder.dateEncodingStrategy = .iso8601
        let data = try encoder.encode(state) + Data([0x0A])
        try data.write(to: fileURL, options: .atomic)
        try FileManager.default.setAttributes([.posixPermissions: 0o600], ofItemAtPath: fileURL.path)
    }
}
