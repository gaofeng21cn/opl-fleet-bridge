import Foundation

public enum AgentRoutingMode: String, Codable, Equatable, Sendable {
    case gatewayActive = "gateway_active"
    case officialSubscription = "official_subscription"
    case unconfigured = "unconfigured"

    public var displayTitle: String {
        switch self {
        case .gatewayActive: return "OPL Gateway 已启用"
        case .officialSubscription: return "官方订阅 / 原生模式"
        case .unconfigured: return "未配置"
        }
    }
}

public struct AgentInstallationStatus: Codable, Equatable, Sendable {
    public let targetID: AgentTargetID
    public let installed: Bool
    public let routingMode: AgentRoutingMode
    public let detectedPaths: [String]
    public let executablePath: String?
    public let summary: String

    public init(
        targetID: AgentTargetID,
        installed: Bool,
        routingMode: AgentRoutingMode,
        detectedPaths: [String],
        executablePath: String? = nil,
        summary: String
    ) {
        self.targetID = targetID
        self.installed = installed
        self.routingMode = routingMode
        self.detectedPaths = detectedPaths
        self.executablePath = executablePath
        self.summary = GatewayRedaction.scrubText(summary)
    }
}

public struct AgentFileChangeItem: Codable, Equatable, Sendable, Identifiable {
    public var id: String { path }
    public let path: String
    public let action: String // "create", "update", "unchanged"
    public let permissionsOctal: String
    public let summary: String

    public init(path: String, action: String, permissionsOctal: String, summary: String) {
        self.path = path
        self.action = action
        self.permissionsOctal = permissionsOctal
        self.summary = GatewayRedaction.scrubText(summary)
    }
}

public struct AgentPlanDiff: Codable, Equatable, Sendable {
    public let targetID: AgentTargetID
    public let targetName: String
    public let installed: Bool
    public let desiredEnabled: Bool
    public let requiredGroupSlug: String
    public let maskedKeyPreview: String
    public let modelWhitelist: [String]
    public let hasChanges: Bool
    public let files: [AgentFileChangeItem]
    public let notes: [String]

    public init(
        targetID: AgentTargetID,
        targetName: String,
        installed: Bool,
        desiredEnabled: Bool,
        requiredGroupSlug: String,
        maskedKeyPreview: String,
        modelWhitelist: [String],
        hasChanges: Bool,
        files: [AgentFileChangeItem],
        notes: [String] = []
    ) {
        self.targetID = targetID
        self.targetName = targetName
        self.installed = installed
        self.desiredEnabled = desiredEnabled
        self.requiredGroupSlug = requiredGroupSlug
        self.maskedKeyPreview = GatewayRedaction.scrubText(maskedKeyPreview)
        self.modelWhitelist = modelWhitelist
        self.hasChanges = hasChanges
        self.files = files
        self.notes = notes.map { GatewayRedaction.scrubText($0) }
    }
}

public struct AgentApplyResult: Codable, Equatable, Sendable {
    public let targetID: AgentTargetID
    public let status: String // "applied", "no_change", "skipped_not_installed", "skipped_missing_key", "failed"
    public let backupBatchID: String?
    public let backupDirectoryPath: String?
    public let writtenFiles: [String]
    public let message: String

    public init(
        targetID: AgentTargetID,
        status: String,
        backupBatchID: String? = nil,
        backupDirectoryPath: String? = nil,
        writtenFiles: [String] = [],
        message: String
    ) {
        self.targetID = targetID
        self.status = status
        self.backupBatchID = backupBatchID
        self.backupDirectoryPath = backupDirectoryPath
        self.writtenFiles = writtenFiles
        self.message = GatewayRedaction.scrubText(message)
    }
}

public struct AgentRollbackResult: Codable, Equatable, Sendable {
    public let targetID: AgentTargetID
    public let status: String // "rolled_back", "no_backup", "failed"
    public let restoredBatchID: String?
    public let restoredFiles: [String]
    public let removedCreatedFiles: [String]
    public let message: String

    public init(
        targetID: AgentTargetID,
        status: String,
        restoredBatchID: String? = nil,
        restoredFiles: [String] = [],
        removedCreatedFiles: [String] = [],
        message: String
    ) {
        self.targetID = targetID
        self.status = status
        self.restoredBatchID = restoredBatchID
        self.restoredFiles = restoredFiles
        self.removedCreatedFiles = removedCreatedFiles
        self.message = GatewayRedaction.scrubText(message)
    }
}

public struct AgentConnectivityReport: Codable, Equatable, Sendable {
    public let targetID: AgentTargetID
    public let ok: Bool
    public let httpStatus: Int?
    public let latencyMs: Int
    public let endpoint: String
    public let verifiedModels: [String]
    public let acpConvergenceVerified: Bool?
    public let message: String

    public init(
        targetID: AgentTargetID,
        ok: Bool,
        httpStatus: Int? = nil,
        latencyMs: Int,
        endpoint: String,
        verifiedModels: [String] = [],
        acpConvergenceVerified: Bool? = nil,
        message: String
    ) {
        self.targetID = targetID
        self.ok = ok
        self.httpStatus = httpStatus
        self.latencyMs = latencyMs
        self.endpoint = endpoint
        self.verifiedModels = verifiedModels
        self.acpConvergenceVerified = acpConvergenceVerified
        self.message = GatewayRedaction.scrubText(message)
    }
}

/// Injectable filesystem layout for all 5 Agent Target Adapters.
/// Guarantees 100% isolation in sandbox tests while defaulting to canonical user paths in production.
public struct AgentEnvironmentPaths: Equatable, Sendable {
    public var homeDirectory: URL
    public var codexHome: URL
    public var codexCustomSource: URL
    public var codexMergedCatalog: URL
    public var codexRuntime: URL?
    public var claudeHome: URL
    public var dshHome: URL
    public var crommaHome: URL
    public var backupRootDirectory: URL
    public var executableSearchPaths: [URL]

    public static func resolvedHomeDirectory(
        environment: [String: String] = ProcessInfo.processInfo.environment
    ) -> URL {
        if let raw = environment["HOME"]?.trimmingCharacters(in: .whitespacesAndNewlines),
           raw.hasPrefix("/") {
            return URL(fileURLWithPath: raw, isDirectory: true)
        }
        return FileManager.default.homeDirectoryForCurrentUser
    }

    public init(
        homeDirectory: URL = AgentEnvironmentPaths.resolvedHomeDirectory(),
        codexHome: URL? = nil,
        codexCustomSource: URL? = nil,
        codexMergedCatalog: URL? = nil,
        codexRuntime: URL? = nil,
        claudeHome: URL? = nil,
        dshHome: URL? = nil,
        crommaHome: URL? = nil,
        backupRootDirectory: URL? = nil,
        executableSearchPaths: [URL]? = nil
    ) {
        let resolvedCodexHome = codexHome ?? homeDirectory.appendingPathComponent(".codex", isDirectory: true)
        self.homeDirectory = homeDirectory
        self.codexHome = resolvedCodexHome
        self.codexCustomSource = codexCustomSource ?? resolvedCodexHome.appendingPathComponent("custom-models.json")
        self.codexMergedCatalog = codexMergedCatalog ?? resolvedCodexHome.appendingPathComponent("models.json")
        self.codexRuntime = codexRuntime
        self.claudeHome = claudeHome ?? homeDirectory.appendingPathComponent(".claude", isDirectory: true)
        self.dshHome = dshHome ?? homeDirectory.appendingPathComponent(".dsh", isDirectory: true)
        self.crommaHome = crommaHome ?? homeDirectory.appendingPathComponent(".crommacode", isDirectory: true)
        self.backupRootDirectory = backupRootDirectory ?? AppConfiguration
            .defaultSupportDirectory(homeDirectory: homeDirectory)
            .appendingPathComponent("Backups", isDirectory: true)
            .appendingPathComponent("Agents", isDirectory: true)
        self.executableSearchPaths = executableSearchPaths ?? [
            homeDirectory.appendingPathComponent(".local/bin", isDirectory: true),
            homeDirectory.appendingPathComponent(".bun/bin", isDirectory: true),
            URL(fileURLWithPath: "/Applications/Antigravity.app/Contents/Resources/app/bin", isDirectory: true),
            URL(fileURLWithPath: "/opt/homebrew/bin", isDirectory: true),
            URL(fileURLWithPath: "/usr/local/bin", isDirectory: true),
            URL(fileURLWithPath: "/usr/bin", isDirectory: true)
        ]
    }

    public static func from(
        configurationURL: URL = AppConfiguration.defaultURL,
        homeDirectory: URL = AgentEnvironmentPaths.resolvedHomeDirectory()
    ) -> AgentEnvironmentPaths {
        if let appConfig = try? AppConfiguration.read(from: configurationURL) {
            let codexHome = (try? AppConfiguration.resolve(
                appConfig.codexHomePath ?? "~/.codex",
                field: "codexHomePath",
                homeDirectory: homeDirectory
            )) ?? homeDirectory.appendingPathComponent(".codex", isDirectory: true)
            let customSource = (try? AppConfiguration.resolve(
                appConfig.customSourcePath,
                field: "customSourcePath",
                homeDirectory: homeDirectory
            )) ?? codexHome.appendingPathComponent("custom-models.json")
            let mergedCatalog = (try? AppConfiguration.resolve(
                appConfig.mergedCatalogPath,
                field: "mergedCatalogPath",
                homeDirectory: homeDirectory
            )) ?? codexHome.appendingPathComponent("models.json")
            let backupBase = (try? AppConfiguration.resolve(
                appConfig.backupDirectoryPath,
                field: "backupDirectoryPath",
                homeDirectory: homeDirectory
            )) ?? AppConfiguration
                .defaultSupportDirectory(homeDirectory: homeDirectory)
                .appendingPathComponent("Backups", isDirectory: true)
            let runtime: URL?
            if let rawRuntime = appConfig.codexRuntimePath, !rawRuntime.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty {
                runtime = try? AppConfiguration.resolve(rawRuntime, field: "codexRuntimePath", homeDirectory: homeDirectory)
            } else {
                runtime = CodexRuntimeLocator.find()
            }
            return AgentEnvironmentPaths(
                homeDirectory: homeDirectory,
                codexHome: codexHome,
                codexCustomSource: customSource,
                codexMergedCatalog: mergedCatalog,
                codexRuntime: runtime,
                backupRootDirectory: backupBase.appendingPathComponent("Agents", isDirectory: true)
            )
        }
        return AgentEnvironmentPaths(homeDirectory: homeDirectory)
    }

    public func findExecutable(named binaryName: String, excluding excludedURL: URL? = nil) -> URL? {
        let fm = FileManager.default
        let standardizedExcluded = excludedURL?.standardizedFileURL.path
        for dir in executableSearchPaths {
            let candidate = dir.appendingPathComponent(binaryName)
            if candidate.standardizedFileURL.path == standardizedExcluded {
                continue
            }
            if fm.isExecutableFile(atPath: candidate.path) {
                return candidate
            }
        }
        return nil
    }
}

public struct AgentDistributionContext: Sendable {
    public let gatewayState: GatewayMetadataState
    public let groupKeys: [String: String]
    public let environmentPaths: AgentEnvironmentPaths
    public let preserveExistingTargetKeys: Bool
    /// Optional fault-injection callback invoked mid-transaction for testing automatic rollback.
    public let faultInjector: (@Sendable (URL) throws -> Void)?

    public init(
        gatewayState: GatewayMetadataState,
        groupKeys: [String: String],
        environmentPaths: AgentEnvironmentPaths,
        preserveExistingTargetKeys: Bool = false,
        faultInjector: (@Sendable (URL) throws -> Void)? = nil
    ) {
        self.gatewayState = gatewayState
        self.groupKeys = groupKeys
        self.environmentPaths = environmentPaths
        self.preserveExistingTargetKeys = preserveExistingTargetKeys
        self.faultInjector = faultInjector
    }

    public func key(forGroupSlug slug: String) -> String? {
        guard let raw = groupKeys[slug.lowercased()]?.trimmingCharacters(in: .whitespacesAndNewlines),
              !raw.isEmpty else {
            return nil
        }
        return raw
    }

    public var primaryProviderKey: String? {
        for preferred in ["codex", "deepseek", "gemini", "claude", "grok", "aws"] {
            if let found = key(forGroupSlug: preferred) {
                return found
            }
        }
        return groupKeys.values.first { !$0.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty }
    }
}

public protocol AgentTargetAdapter: Sendable {
    var targetID: AgentTargetID { get }
    var displayName: String { get }
    var environmentPaths: AgentEnvironmentPaths { get }

    func detectInstalled() -> AgentInstallationStatus
    func planDiff(context: AgentDistributionContext) throws -> AgentPlanDiff
    func applyAtomicallyWithBackup(context: AgentDistributionContext) throws -> AgentApplyResult
    func rollbackLastBackup() throws -> AgentRollbackResult
    func verifyConnectivity(
        context: AgentDistributionContext,
        transport: GatewayHTTPTransport
    ) async -> AgentConnectivityReport
}

// MARK: - Shared Atomic Write & Timestamped Backup Engine

public struct PlannedFileWrite: Sendable {
    public let targetURL: URL
    public let data: Data
    public let permissions: Int
    public let summary: String

    public init(targetURL: URL, data: Data, permissions: Int = 0o600, summary: String) {
        self.targetURL = targetURL
        self.data = data
        self.permissions = permissions
        self.summary = summary
    }
}

private struct BackupManifestEntry: Codable {
    let originalPath: String
    let existedBefore: Bool
    let originalPermissions: Int?
    let snapshotFileName: String?
}

private struct BackupBatchManifest: Codable {
    let batchID: String
    let targetID: String
    let createdAt: String
    var rolledBack: Bool
    let entries: [BackupManifestEntry]
}

public enum AtomicFileBackupError: LocalizedError {
    case writeFailedAndRolledBack(String)
    case rollbackFailed(String)

    public var errorDescription: String? {
        switch self {
        case .writeFailedAndRolledBack(let detail):
            return "写入配置失败，已自动回滚原文件：\(GatewayRedaction.scrubText(detail))"
        case .rollbackFailed(let detail):
            return "回滚备份失败：\(GatewayRedaction.scrubText(detail))"
        }
    }
}

public struct AtomicFileBackupEngine: Sendable {
    public let backupRootDirectory: URL

    public init(backupRootDirectory: URL) {
        self.backupRootDirectory = backupRootDirectory
    }

    public func previewChanges(for writes: [PlannedFileWrite]) -> (items: [AgentFileChangeItem], hasChanges: Bool) {
        let fm = FileManager.default
        var items: [AgentFileChangeItem] = []
        var anyChanged = false

        for write in writes {
            let permString = String(format: "%04o", write.permissions)
            if fm.fileExists(atPath: write.targetURL.path),
               let existingData = try? Data(contentsOf: write.targetURL) {
                let attrs = try? fm.attributesOfItem(atPath: write.targetURL.path)
                let currentPerm = (attrs?[.posixPermissions] as? NSNumber)?.intValue
                let permMatches = currentPerm == nil || (currentPerm! & 0o777) == write.permissions
                if existingData == write.data && permMatches {
                    items.append(AgentFileChangeItem(
                        path: write.targetURL.path,
                        action: "unchanged",
                        permissionsOctal: permString,
                        summary: "已是最新状态（\(write.summary)）"
                    ))
                } else {
                    anyChanged = true
                    items.append(AgentFileChangeItem(
                        path: write.targetURL.path,
                        action: "update",
                        permissionsOctal: permString,
                        summary: write.summary
                    ))
                }
            } else {
                anyChanged = true
                items.append(AgentFileChangeItem(
                    path: write.targetURL.path,
                    action: "create",
                    permissionsOctal: permString,
                    summary: write.summary
                ))
            }
        }
        return (items, anyChanged)
    }

    /// Snapshots all target files into a timestamped backup directory (`0700` dir, `0600` files),
    /// writes sibling temp files, enforces permissions (`0600` or `0755`), atomically swaps into place,
    /// and automatically rolls back every touched file if any step fails.
    public func applyAtomically(
        targetID: AgentTargetID,
        writes: [PlannedFileWrite],
        faultInjector: (@Sendable (URL) throws -> Void)? = nil
    ) throws -> (batchID: String?, backupDir: URL?, writtenPaths: [String]) {
        let preview = previewChanges(for: writes)
        guard preview.hasChanges else {
            return (nil, nil, [])
        }

        let fm = FileManager.default
        let timestamp = Self.compactTimestamp()
        let batchID = "\(timestamp)-\(UUID().uuidString.prefix(8))"
        let targetBackupRoot = backupRootDirectory.appendingPathComponent(targetID.rawValue, isDirectory: true)
        let batchDir = targetBackupRoot.appendingPathComponent(batchID, isDirectory: true)
        try fm.createDirectory(at: batchDir, withIntermediateDirectories: true, attributes: [.posixPermissions: 0o700])
        try fm.setAttributes([.posixPermissions: 0o700], ofItemAtPath: batchDir.path)

        var entries: [BackupManifestEntry] = []
        for (index, write) in writes.enumerated() {
            let path = write.targetURL.path
            if fm.fileExists(atPath: path) {
                let attrs = try fm.attributesOfItem(atPath: path)
                let perms = ((attrs[.posixPermissions] as? NSNumber)?.intValue).map { $0 & 0o777 }
                let snapshotName = String(format: "%02d-%@", index, write.targetURL.lastPathComponent)
                let snapshotURL = batchDir.appendingPathComponent(snapshotName)
                let originalData = try Data(contentsOf: write.targetURL)
                try originalData.write(to: snapshotURL, options: .atomic)
                try fm.setAttributes([.posixPermissions: 0o600], ofItemAtPath: snapshotURL.path)
                entries.append(BackupManifestEntry(
                    originalPath: path,
                    existedBefore: true,
                    originalPermissions: perms,
                    snapshotFileName: snapshotName
                ))
            } else {
                entries.append(BackupManifestEntry(
                    originalPath: path,
                    existedBefore: false,
                    originalPermissions: nil,
                    snapshotFileName: nil
                ))
            }
        }

        let manifest = BackupBatchManifest(
            batchID: batchID,
            targetID: targetID.rawValue,
            createdAt: ISO8601DateFormatter().string(from: Date()),
            rolledBack: false,
            entries: entries
        )
        let manifestURL = batchDir.appendingPathComponent("manifest.json")
        let manifestData = try JSONEncoder.pretty.encode(manifest)
        try manifestData.write(to: manifestURL, options: .atomic)
        try fm.setAttributes([.posixPermissions: 0o600], ofItemAtPath: manifestURL.path)

        var writtenPaths: [String] = []
        do {
            for write in writes {
                let parentDir = write.targetURL.deletingLastPathComponent()
                if !fm.fileExists(atPath: parentDir.path) {
                    try fm.createDirectory(
                        at: parentDir,
                        withIntermediateDirectories: true,
                        attributes: [.posixPermissions: 0o700]
                    )
                }
                let tempURL = parentDir.appendingPathComponent(
                    ".\(write.targetURL.lastPathComponent).tmp.\(UUID().uuidString)"
                )
                defer { try? fm.removeItem(at: tempURL) }

                try write.data.write(to: tempURL)
                try fm.setAttributes([.posixPermissions: write.permissions], ofItemAtPath: tempURL.path)

                if let faultInjector {
                    try faultInjector(write.targetURL)
                }

                if fm.fileExists(atPath: write.targetURL.path) {
                    _ = try fm.replaceItemAt(write.targetURL, withItemAt: tempURL)
                } else {
                    try fm.moveItem(at: tempURL, to: write.targetURL)
                }
                try fm.setAttributes([.posixPermissions: write.permissions], ofItemAtPath: write.targetURL.path)
                writtenPaths.append(write.targetURL.path)
            }
            return (batchID, batchDir, writtenPaths)
        } catch {
            // Immediate automatic rollback!
            _ = try? restore(batchDirectory: batchDir, manifest: manifest)
            throw AtomicFileBackupError.writeFailedAndRolledBack(error.localizedDescription)
        }
    }

    public func rollbackLatest(for targetID: AgentTargetID) throws -> AgentRollbackResult {
        let fm = FileManager.default
        let targetBackupRoot = backupRootDirectory.appendingPathComponent(targetID.rawValue, isDirectory: true)
        guard fm.fileExists(atPath: targetBackupRoot.path),
              let children = try? fm.contentsOfDirectory(
                  at: targetBackupRoot,
                  includingPropertiesForKeys: nil,
                  options: [.skipsHiddenFiles]
              ) else {
            return AgentRollbackResult(
                targetID: targetID,
                status: "no_backup",
                message: "\(targetID.displayName) 暂无可还原的历史备份快照"
            )
        }

        let sortedDirs = children.sorted { $0.lastPathComponent > $1.lastPathComponent }
        for dir in sortedDirs {
            let manifestURL = dir.appendingPathComponent("manifest.json")
            guard let data = try? Data(contentsOf: manifestURL),
                  var manifest = try? JSONDecoder().decode(BackupBatchManifest.self, from: data),
                  !manifest.rolledBack else {
                continue
            }
            let (restored, removed) = try restore(batchDirectory: dir, manifest: manifest)
            manifest.rolledBack = true
            if let updatedData = try? JSONEncoder.pretty.encode(manifest) {
                try? updatedData.write(to: manifestURL, options: .atomic)
            }
            return AgentRollbackResult(
                targetID: targetID,
                status: "rolled_back",
                restoredBatchID: manifest.batchID,
                restoredFiles: restored,
                removedCreatedFiles: removed,
                message: "已从备份批次 \(manifest.batchID) 还原 \(restored.count) 个文件（清理新增文件 \(removed.count) 个）"
            )
        }

        return AgentRollbackResult(
            targetID: targetID,
            status: "no_backup",
            message: "\(targetID.displayName) 暂无未还原的备份快照"
        )
    }

    private func restore(
        batchDirectory: URL,
        manifest: BackupBatchManifest
    ) throws -> (restored: [String], removed: [String]) {
        let fm = FileManager.default
        var restored: [String] = []
        var removed: [String] = []

        for entry in manifest.entries {
            let targetURL = URL(fileURLWithPath: entry.originalPath)
            if entry.existedBefore, let snapName = entry.snapshotFileName {
                let snapURL = batchDirectory.appendingPathComponent(snapName)
                let snapData = try Data(contentsOf: snapURL)
                let parentDir = targetURL.deletingLastPathComponent()
                try fm.createDirectory(at: parentDir, withIntermediateDirectories: true)
                let tempURL = parentDir.appendingPathComponent(".\(targetURL.lastPathComponent).rollback.\(UUID().uuidString)")
                defer { try? fm.removeItem(at: tempURL) }
                try snapData.write(to: tempURL)
                let perms = entry.originalPermissions ?? 0o600
                try fm.setAttributes([.posixPermissions: perms], ofItemAtPath: tempURL.path)
                if fm.fileExists(atPath: targetURL.path) {
                    _ = try fm.replaceItemAt(targetURL, withItemAt: tempURL)
                } else {
                    try fm.moveItem(at: tempURL, to: targetURL)
                }
                try fm.setAttributes([.posixPermissions: perms], ofItemAtPath: targetURL.path)
                restored.append(entry.originalPath)
            } else if !entry.existedBefore {
                if fm.fileExists(atPath: targetURL.path) {
                    try fm.removeItem(at: targetURL)
                    removed.append(entry.originalPath)
                }
            }
        }
        return (restored, removed)
    }

    private static func compactTimestamp() -> String {
        let formatter = DateFormatter()
        formatter.locale = Locale(identifier: "en_US_POSIX")
        formatter.timeZone = TimeZone(secondsFromGMT: 0)
        formatter.dateFormat = "yyyyMMdd'T'HHmmss'Z'"
        return formatter.string(from: Date())
    }
}

// MARK: - Multi-Agent Distribution Orchestrator (with Per-Target Fault Isolation)

public struct AgentDistributionOrchestrator: Sendable {
    public let environmentPaths: AgentEnvironmentPaths
    public let secretStore: GatewaySecretStore
    public let metadataStore: GatewayMetadataStore
    public let transport: GatewayHTTPTransport

    public init(
        environmentPaths: AgentEnvironmentPaths = AgentEnvironmentPaths(),
        secretStore: GatewaySecretStore = FileBackedGatewaySecretStore.defaultStore(),
        metadataStore: GatewayMetadataStore = GatewayMetadataStore(),
        transport: GatewayHTTPTransport = URLSessionGatewayTransport()
    ) {
        self.environmentPaths = environmentPaths
        self.secretStore = secretStore
        self.metadataStore = metadataStore
        self.transport = transport
    }

    public func allAdapters() -> [any AgentTargetAdapter] {
        [
            CodexAdapter(environmentPaths: environmentPaths),
            ClaudeCodeAdapter(environmentPaths: environmentPaths),
            DeepSeekHarnessAdapter(environmentPaths: environmentPaths),
            CrommaCodeAdapter(environmentPaths: environmentPaths),
            AgyAdapter(environmentPaths: environmentPaths)
        ]
    }

    public func adapter(for targetID: AgentTargetID) -> any AgentTargetAdapter {
        switch targetID {
        case .codex: return CodexAdapter(environmentPaths: environmentPaths)
        case .claudeCode: return ClaudeCodeAdapter(environmentPaths: environmentPaths)
        case .deepSeekHarness: return DeepSeekHarnessAdapter(environmentPaths: environmentPaths)
        case .crommaCode: return CrommaCodeAdapter(environmentPaths: environmentPaths)
        case .agy: return AgyAdapter(environmentPaths: environmentPaths)
        }
    }

    public func makeContext(
        overrideState: GatewayMetadataState? = nil,
        groupSlugs: Set<String>? = nil,
        preserveExistingTargetKeys: Bool = false,
        faultInjector: (@Sendable (URL) throws -> Void)? = nil
    ) -> AgentDistributionContext {
        let state = overrideState ?? metadataStore.load()
        var groupKeys: [String: String] = [:]
        if let requestedSlugs = groupSlugs {
            for rawSlug in requestedSlugs.map({ $0.lowercased() }).sorted() where groupKeys[rawSlug] == nil {
                if let key = try? secretStore.readGroupKey(rawSlug), !key.isEmpty {
                    groupKeys[rawSlug] = key
                }
            }
        } else {
            for group in GatewayGroupCatalog.knownGroups {
                if let key = try? secretStore.readGroupKey(group.slug), !key.isEmpty {
                    groupKeys[group.slug] = key
                }
            }
            for group in state.availableGroups where groupKeys[group.slug] == nil {
                if let key = try? secretStore.readGroupKey(group.slug), !key.isEmpty {
                    groupKeys[group.slug] = key
                }
            }
        }
        return AgentDistributionContext(
            gatewayState: state,
            groupKeys: groupKeys,
            environmentPaths: environmentPaths,
            preserveExistingTargetKeys: preserveExistingTargetKeys,
            faultInjector: faultInjector
        )
    }

    public func detectAll() -> [AgentInstallationStatus] {
        allAdapters().map { $0.detectInstalled() }
    }

    public func plan(targets: [AgentTargetID] = AgentTargetID.allCases) -> [Result<AgentPlanDiff, Error>] {
        let context = makeContext(groupSlugs: Set(targets.flatMap(\.requiredGroupSlugs)))
        return targets.map { id in
            Result {
                try adapter(for: id).planDiff(context: context)
            }
        }
    }

    /// Applies configurations across requested targets with strict per-target fault isolation:
    /// an uninstalled or failing target never blocks other targets.
    public func apply(
        targets: [AgentTargetID] = AgentTargetID.allCases,
        onlyInstalled: Bool = false,
        preserveExistingTargetKeys: Bool = false
    ) -> [AgentApplyResult] {
        var state = metadataStore.load()
        let adaptersWithStatus = targets.map { id -> (AgentTargetID, any AgentTargetAdapter, Bool) in
            let currentAdapter = adapter(for: id)
            let installed = currentAdapter.detectInstalled().installed
            return (id, currentAdapter, !onlyInstalled || installed)
        }
        let activeTargets = adaptersWithStatus.filter(\.2).map(\.0)
        let context = makeContext(
            overrideState: state,
            groupSlugs: Set(activeTargets.flatMap(\.requiredGroupSlugs)),
            preserveExistingTargetKeys: preserveExistingTargetKeys
        )
        var results: [AgentApplyResult] = []

        for (id, currentAdapter, shouldApply) in adaptersWithStatus {
            if !shouldApply {
                results.append(AgentApplyResult(
                    targetID: id,
                    status: "skipped_not_installed",
                    message: "\(id.displayName) 未在本机检测到安装目录，已跳过"
                ))
                continue
            }
            do {
                let result = try currentAdapter.applyAtomicallyWithBackup(context: context)
                if result.status == "applied" || result.status == "no_change" {
                    var pref = state.agentPreferences[id.rawValue] ?? AgentTargetPreference()
                    if result.status == "applied" {
                        pref.lastAppliedAt = Date()
                        if let batchID = result.backupBatchID {
                            pref.lastBackupBatchID = batchID
                        }
                    }
                    state.agentPreferences[id.rawValue] = pref
                    state.appendLog(
                        category: "agent.apply",
                        message: "[\(id.displayName)] \(result.message)"
                    )
                }
                results.append(result)
            } catch {
                let failed = AgentApplyResult(
                    targetID: id,
                    status: "failed",
                    message: error.localizedDescription
                )
                state.appendLog(
                    category: "agent.apply",
                    level: "error",
                    message: "[\(id.displayName)] 应用失败：\(error.localizedDescription)"
                )
                results.append(failed)
            }
        }

        try? metadataStore.save(state)
        return results
    }

    public func rollback(targets: [AgentTargetID]) -> [AgentRollbackResult] {
        var state = metadataStore.load()
        var results: [AgentRollbackResult] = []
        for id in targets {
            do {
                let res = try adapter(for: id).rollbackLastBackup()
                state.appendLog(
                    category: "agent.rollback",
                    message: "[\(id.displayName)] \(res.message)"
                )
                results.append(res)
            } catch {
                let failed = AgentRollbackResult(
                    targetID: id,
                    status: "failed",
                    message: error.localizedDescription
                )
                state.appendLog(
                    category: "agent.rollback",
                    level: "error",
                    message: "[\(id.displayName)] 回滚失败：\(error.localizedDescription)"
                )
                results.append(failed)
            }
        }
        try? metadataStore.save(state)
        return results
    }

    public func doctor(targets: [AgentTargetID] = AgentTargetID.allCases) async -> [AgentConnectivityReport] {
        let context = makeContext(groupSlugs: Set(targets.flatMap(\.requiredGroupSlugs)))
        var reports: [AgentConnectivityReport] = []
        for id in targets {
            let report = await adapter(for: id).verifyConnectivity(context: context, transport: transport)
            reports.append(report)
        }
        var state = metadataStore.load()
        for report in reports {
            var pref = state.agentPreferences[report.targetID.rawValue] ?? AgentTargetPreference()
            pref.lastVerifiedAt = Date()
            pref.lastVerificationOK = report.ok
            pref.lastVerificationSummary = report.message
            pref.lastLatencyMs = report.latencyMs
            state.agentPreferences[report.targetID.rawValue] = pref
        }
        try? metadataStore.save(state)
        return reports
    }

    /// Synchronizes all installed & enabled agents affected by pending model whitelist diffs, then clears resolved diffs.
    public func syncAffectedAgentsForPendingModelChanges() -> [AgentApplyResult] {
        let state = metadataStore.load()
        guard !state.pendingModelChanges.isEmpty else { return [] }
        var affectedSet = Set<AgentTargetID>()
        for diff in state.pendingModelChanges {
            for target in diff.affectedTargets {
                affectedSet.insert(target)
            }
        }
        let orderedTargets = AgentTargetID.allCases.filter {
            affectedSet.contains($0) && state.isAgentEnabled($0)
        }
        let results = apply(targets: orderedTargets, onlyInstalled: true, preserveExistingTargetKeys: true)
        let anyFailed = results.contains { $0.status == "failed" }
        if !anyFailed {
            var latest = metadataStore.load()
            latest.pendingModelChanges.removeAll()
            latest.appendLog(
                category: "gateway.models.sync",
                message: "已将最新分组模型白名单联动同步至受影响 Agent（\(orderedTargets.map(\.displayName).joined(separator: ", "))）"
            )
            try? metadataStore.save(latest)
        }
        return results
    }
}
