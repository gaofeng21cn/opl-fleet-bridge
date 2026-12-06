@testable import CodexModelCore
import Foundation

struct IsolatedAdapterSandbox {
    let root: URL
    let envPaths: AgentEnvironmentPaths
    let secretStore = InMemorySecretStore()
    let metadataStore: GatewayMetadataStore

    var codexVal: String { SyntheticTestFixture.key(AgentTargetID.codex.requiredGroupSlug) }
    var claudeVal: String { SyntheticTestFixture.key(AgentTargetID.claudeCode.requiredGroupSlug) }
    var deepseekVal: String { SyntheticTestFixture.key(AgentTargetID.deepSeekHarness.requiredGroupSlug) }
    var geminiVal: String { SyntheticTestFixture.key(AgentTargetID.crommaCode.requiredGroupSlug) }

    init() throws {
        root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString, isDirectory: true)
        let home = root.appendingPathComponent("home-box", isDirectory: true)
        let binDir = root.appendingPathComponent("bin-box", isDirectory: true)
        try FileManager.default.createDirectory(at: home, withIntermediateDirectories: true)
        try FileManager.default.createDirectory(at: binDir, withIntermediateDirectories: true)

        envPaths = AgentEnvironmentPaths(
            homeDirectory: home,
            backupRootDirectory: root.appendingPathComponent("Backups/Agents", isDirectory: true),
            executableSearchPaths: [binDir]
        )

        for target in AgentTargetID.allCases {
            let group = target.requiredGroupSlug
            try secretStore.writeGroupKey(SyntheticTestFixture.key(group), for: group)
        }

        metadataStore = GatewayMetadataStore(fileURL: root.appendingPathComponent("gateway-state.json"))
        var state = GatewayMetadataState(hostIdentifier: "test-host")
        for group in GatewayGroupCatalog.knownGroups where !group.defaultModels.isEmpty {
            state.modelCache[group.slug] = GatewayGroupModelCache(
                groupSlug: group.slug,
                modelIDs: group.defaultModels,
                endpoint: "https://gateway.medopl.com"
            )
        }
        try metadataStore.save(state)
    }

    func cleanup() {
        try? FileManager.default.removeItem(at: root)
    }

    func makeOrchestrator() -> AgentDistributionOrchestrator {
        let transport = MockGatewayTransport { _ in
            (200, ["data": [["id": "ok"]], "models": [["name": "models/gemini-4-neon"]]])
        }
        return AgentDistributionOrchestrator(
            environmentPaths: envPaths,
            secretStore: secretStore,
            metadataStore: metadataStore,
            transport: transport
        )
    }

    func posixMode(of url: URL) throws -> Int {
        let attrs = try FileManager.default.attributesOfItem(atPath: url.path)
        return ((attrs[.posixPermissions] as? NSNumber)?.intValue ?? 0) & 0o777
    }
}
