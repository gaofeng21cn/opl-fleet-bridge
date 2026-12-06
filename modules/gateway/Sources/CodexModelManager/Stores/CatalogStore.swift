import AppKit
import CodexModelCore
import Foundation

@MainActor
final class CatalogStore: ObservableObject {
    @Published private(set) var snapshot = CatalogSnapshot.empty
    @Published private(set) var isRefreshing = false
    @Published private(set) var isSyncing = false
    @Published private(set) var isAddingModel = false
    @Published private(set) var isDeletingModel = false
    @Published private(set) var isSavingReasoning = false
    @Published private(set) var isApplyingConfiguration = false
    @Published var errorMessage: String?
    @Published var isPresentingAddModel = false

    @Published private(set) var paths: CatalogPaths?
    @Published private(set) var configuration: AppConfiguration?
    let configurationURL: URL
    private var service: CatalogDataService?
    private var configurationErrorMessage: String?
    private var didAttemptLaunchAgentRepair = false

    var isConfigured: Bool { service != nil }
    var isBusy: Bool { isSyncing || isAddingModel || isDeletingModel || isSavingReasoning || isApplyingConfiguration }

    init(configurationURL: URL = AppConfiguration.defaultURL) {
        self.configurationURL = configurationURL
        do {
            let configuration = try AppConfiguration.read(from: configurationURL)
            let paths = try configuration.resolved()
            self.configuration = configuration
            self.paths = paths
            self.service = CatalogDataService(paths: paths)
            self.configurationErrorMessage = nil
        } catch {
            self.configuration = nil
            self.paths = nil
            self.service = nil
            self.configurationErrorMessage = error.localizedDescription
        }
    }

    init(service: CatalogDataService, configurationURL: URL = AppConfiguration.defaultURL) {
        self.configurationURL = configurationURL
        self.configuration = nil
        self.paths = service.paths
        self.service = service
        self.configurationErrorMessage = nil
    }

    func recommendedConfiguration() throws -> AppConfiguration {
        try AppConfiguration.recommended()
    }

    func applyConfiguration(_ configuration: AppConfiguration) async -> Bool {
        guard !isBusy else { return false }
        isApplyingConfiguration = true
        defer { isApplyingConfiguration = false }
        do {
            let configurationURL = configurationURL
            let helperURL = Self.packagedHelperURL
            let result = try await Task.detached(priority: .userInitiated) {
                try SetupService().apply(
                    configuration: configuration,
                    configurationURL: configurationURL,
                    helperURL: helperURL
                )
            }.value
            self.configuration = configuration
            self.paths = result.paths
            self.service = CatalogDataService(paths: result.paths)
            self.configurationErrorMessage = nil
            await refresh()
            return true
        } catch {
            errorMessage = error.localizedDescription
            return false
        }
    }

    func refresh() async {
        guard !isRefreshing else { return }
        guard let service else {
            errorMessage = configurationErrorMessage
            return
        }
        let pathsForRepair: CatalogPaths?
        if !didAttemptLaunchAgentRepair, let currentPaths = paths {
            didAttemptLaunchAgentRepair = true
            pathsForRepair = currentPaths
        } else {
            pathsForRepair = nil
        }
        let helperURL = Self.packagedHelperURL
        let configURL = configurationURL
        isRefreshing = true
        defer { isRefreshing = false }
        do {
            let service = service
            snapshot = try await Task.detached(priority: .userInitiated) {
                if let pathsForRepair {
                    LaunchAgentInstaller.repairHelperPathIfNeeded(
                        paths: pathsForRepair,
                        helperURL: helperURL,
                        configurationURL: configURL
                    )
                }
                return try service.loadSnapshot()
            }.value
        } catch {
            errorMessage = error.localizedDescription
        }
    }

    func syncNow() async {
        guard !isBusy else { return }
        guard let service else {
            errorMessage = configurationErrorMessage
            return
        }
        isSyncing = true
        defer { isSyncing = false }
        do {
            let service = service
            try await Task.detached(priority: .userInitiated) {
                try service.runSync()
            }.value
            await refresh()
        } catch {
            errorMessage = error.localizedDescription
            await refresh()
        }
    }

    func addModel(_ draft: NewModelDraft) async -> Bool {
        guard !isBusy else { return false }
        guard let service else {
            errorMessage = configurationErrorMessage
            return false
        }
        isAddingModel = true
        defer { isAddingModel = false }
        do {
            let service = service
            try await Task.detached(priority: .userInitiated) {
                try service.addCustomModel(draft)
                try service.runSync()
            }.value
            await refresh()
            return true
        } catch {
            errorMessage = error.localizedDescription
            await refresh()
            return false
        }
    }

    func reveal(_ url: URL) {
        NSWorkspace.shared.activateFileViewerSelecting([url])
    }

    func deleteModel(_ model: CatalogModel) async -> Bool {
        guard !isBusy, model.source == .custom, let service else { return false }
        isDeletingModel = true
        defer { isDeletingModel = false }
        do {
            try await Task.detached(priority: .userInitiated) {
                try service.deleteCustomModel(slug: model.slug)
                do {
                    try service.runSync()
                } catch {
                    throw AppError.invalidData("删除已保存，目录同步未完成。请点击“立即同步”重试。\n\(error.localizedDescription)")
                }
            }.value
            await refresh()
            return true
        } catch {
            errorMessage = error.localizedDescription
            await refresh()
            return false
        }
    }

    func updateReasoning(_ settings: ReasoningSettings, for slug: String) async -> Bool {
        guard !isBusy, let service else { return false }
        isSavingReasoning = true
        defer { isSavingReasoning = false }
        do {
            try await Task.detached(priority: .userInitiated) {
                try service.updateReasoning(settings, for: slug)
                try service.runSync()
            }.value
            await refresh()
            return true
        } catch {
            errorMessage = error.localizedDescription
            await refresh()
            return false
        }
    }

    func setVisibility(_ visibility: ModelVisibility?, for slug: String) async {
        do {
            var updated = try AppConfiguration.read(from: configurationURL)
            var overrides = updated.visibilityOverrides ?? [:]
            overrides[slug] = visibility
            updated.visibilityOverrides = overrides
            _ = await applyConfiguration(updated)
        } catch {
            errorMessage = error.localizedDescription
        }
    }

    func setContextOverride(_ override: ModelFieldOverrides, for slug: String) async -> Bool {
        guard !isBusy, snapshot.officialModels.contains(where: { $0.slug == slug }) else { return false }
        isApplyingConfiguration = true
        defer { isApplyingConfiguration = false }
        do {
            try override.validate()
            var updated = try AppConfiguration.read(from: configurationURL)
            var overrides = updated.modelOverrides ?? [:]
            overrides[slug] = override.isEmpty ? nil : override
            updated.modelOverrides = overrides
            let configuration = updated
            let configurationURL = configurationURL
            let helperURL = Self.packagedHelperURL
            let result = try await Task.detached(priority: .userInitiated) {
                let paths = try configuration.resolved()
                try FileManager.default.createDirectory(at: paths.backupDirectory, withIntermediateDirectories: true)
                try FileManager.default.copyItem(
                    at: configurationURL,
                    to: paths.backupDirectory.appendingPathComponent("app-config.\(UUID().uuidString).json")
                )
                return try SetupService().apply(
                    configuration: configuration,
                    configurationURL: configurationURL,
                    helperURL: helperURL,
                    updateCodexConfiguration: false,
                    installDailySync: false
                )
            }.value
            self.configuration = configuration
            self.paths = result.paths
            self.service = CatalogDataService(paths: result.paths)
            await refresh()
            return true
        } catch {
            errorMessage = error.localizedDescription
            return false
        }
    }

    private static var packagedHelperURL: URL {
        Bundle.main.bundleURL
            .appendingPathComponent("Contents", isDirectory: true)
            .appendingPathComponent("Helpers", isDirectory: true)
            .appendingPathComponent("CodexModelSync")
    }
}
