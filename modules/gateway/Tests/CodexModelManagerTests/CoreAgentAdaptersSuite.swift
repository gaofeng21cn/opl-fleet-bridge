@testable import CodexModelCore
import Foundation
import Testing
import TOMLKit

@Suite("Codex, Claude Code & DeepSeek Harness Adapters")
struct CoreAgentAdaptersSuite {
    @Test("CodexAdapter preserves TOML layout, user custom models, 0600 mode, and rollback")
    func verifyCodexAdapter() throws {
        let fx = try IsolatedAdapterSandbox()
        defer { fx.cleanup() }

        try FileManager.default.createDirectory(at: fx.envPaths.codexHome, withIntermediateDirectories: true)
        let orchestrator = fx.makeOrchestrator()
        let adapter = CodexAdapter(environmentPaths: fx.envPaths)

        let plannedBefore = try adapter.planDiff(context: orchestrator.makeContext())
        let configURL = URL(fileURLWithPath: try #require(plannedBefore.files.first?.path))

        let originalTOML = "# Keep top comment\nmodel_provider = \"openai\"\n\n[profiles.research]\nmodel = \"o3-pro\"\n\n[mcp_servers.demo]\ncommand = \"demo\"\n"
        try Data(originalTOML.utf8).write(to: configURL)

        let userCustom = Data(#"{"schema":"codex_model_manager_custom_models.v1","models":[{"slug":"my-local-model","priority":1000}]}"#.utf8)
        try userCustom.write(to: fx.envPaths.codexCustomSource)

        #expect(adapter.detectInstalled().installed == true)
        #expect(adapter.detectInstalled().routingMode == .officialSubscription)

        let diff = try adapter.planDiff(context: orchestrator.makeContext())
        #expect(diff.hasChanges == true)
        #expect(diff.files.count == 1)
        #expect(diff.files[0].path == configURL.path)
        #expect(!diff.maskedKeyPreview.contains("001122334455"))

        let firstApply = try adapter.applyAtomicallyWithBackup(context: orchestrator.makeContext())
        #expect(firstApply.status == "applied")
        #expect(firstApply.writtenFiles == [configURL.path])
        #expect(try fx.posixMode(of: configURL) == 0o600)
        #expect(try adapter.applyAtomicallyWithBackup(context: orchestrator.makeContext()).status == "no_change")

        let writtenTOML = try String(contentsOf: configURL, encoding: .utf8)
        #expect(writtenTOML.contains("# Keep top comment"))
        #expect(writtenTOML.contains("[profiles.research]"))
        #expect(writtenTOML.contains("[mcp_servers.demo]"))
        let table = try TOMLTable(string: writtenTOML)
        #expect(table["model_provider"]?.tomlValue.string == "gflab")
        let gflabTable = try #require(table["model_providers"]?.tomlValue.table?["gflab"]?.tomlValue.table)
        #expect(gflabTable["base_url"]?.tomlValue.string == "https://gateway.medopl.com/v1")
        #expect(gflabTable["requires_openai_auth"]?.tomlValue.bool == true)

        // CodexAdapter MUST leave ~/.codex/custom-models.json completely untouched!
        #expect(try Data(contentsOf: fx.envPaths.codexCustomSource) == userCustom)

        let rolledBack = try adapter.rollbackLastBackup()
        #expect(rolledBack.status == "rolled_back")
        #expect(try String(contentsOf: configURL, encoding: .utf8) == originalTOML)
        #expect(try Data(contentsOf: fx.envPaths.codexCustomSource) == userCustom)
    }

    @Test("ClaudeCodeAdapter preserves unknown fields, switches modes, enforces 0600, and rolls back on fault")
    func verifyClaudeAdapter() throws {
        let fx = try IsolatedAdapterSandbox()
        defer { fx.cleanup() }

        try FileManager.default.createDirectory(at: fx.envPaths.claudeHome, withIntermediateDirectories: true)
        let orchestrator = fx.makeOrchestrator()
        let adapter = ClaudeCodeAdapter(environmentPaths: fx.envPaths)

        let planned = try adapter.planDiff(context: orchestrator.makeContext())
        let targetFileURL = URL(fileURLWithPath: try #require(planned.files.first?.path))

        let seedDict: [String: Any] = [
            "customToggle": true,
            "env": ["USER_CUSTOM_VAR": "enabled"]
        ]
        let originalData = try JSONSerialization.data(withJSONObject: seedDict, options: [.prettyPrinted, .sortedKeys])
        try originalData.write(to: targetFileURL)

        let failingContext = orchestrator.makeContext { _ in
            throw NSError(domain: "SimulatedFault", code: 5)
        }
        #expect(throws: Error.self) {
            _ = try adapter.applyAtomicallyWithBackup(context: failingContext)
        }
        #expect(try Data(contentsOf: targetFileURL) == originalData)

        let applied = try adapter.applyAtomicallyWithBackup(context: orchestrator.makeContext())
        #expect(applied.status == "applied")
        #expect(try fx.posixMode(of: targetFileURL) == 0o600)
        #expect(adapter.detectInstalled().routingMode == .gatewayActive)

        let parsed = try #require(JSONSerialization.jsonObject(with: Data(contentsOf: targetFileURL)) as? [String: Any])
        #expect(parsed["customToggle"] as? Bool == true)
        let env = try #require(parsed["env"] as? [String: String])
        #expect(env["USER_CUSTOM_VAR"] == "enabled")
        #expect(env.count == 3)

        #expect(try adapter.applyAtomicallyWithBackup(context: orchestrator.makeContext()).status == "no_change")

        var paused = fx.metadataStore.load()
        paused.setAgentEnabled(false, for: .claudeCode)
        try fx.metadataStore.save(paused)
        _ = try adapter.applyAtomicallyWithBackup(context: orchestrator.makeContext())
        #expect(adapter.detectInstalled().routingMode == .officialSubscription)

        let afterPause = try #require(JSONSerialization.jsonObject(with: Data(contentsOf: targetFileURL)) as? [String: Any])
        let envAfter = try #require(afterPause["env"] as? [String: String])
        #expect(envAfter == ["USER_CUSTOM_VAR": "enabled"])
    }

    @Test("DeepSeekHarnessAdapter maintains 0600 YAML files preserving existing blocks and fault isolation")
    func verifyDSHAdapterAndIsolation() throws {
        let fx = try IsolatedAdapterSandbox()
        defer { fx.cleanup() }

        let desktopProfile = fx.envPaths.dshHome.appendingPathComponent("profiles/desktop", isDirectory: true)
        let webProfile = fx.envPaths.dshHome.appendingPathComponent("profiles/web", isDirectory: true)
        try FileManager.default.createDirectory(at: desktopProfile, withIntermediateDirectories: true)
        try FileManager.default.createDirectory(at: webProfile, withIntermediateDirectories: true)

        let patchURL = desktopProfile.appendingPathComponent("cordis.patch.yml")
        let initialPatch = "- id: custom-plugin-entry\n  config:\n    mode: workspace-write\n"
        try Data(initialPatch.utf8).write(to: patchURL)

        let webPatchURL = webProfile.appendingPathComponent("cordis.patch.yml")

        let renderedYAML = try DeepSeekHarnessAdapter.updateCredentialsYAML(
            original: "version: 1\nrefs:\n  OTHER_REF: keep_val\nrecords:\n  client-connection/browser-session:\n    kind: grant\n",
            apiKey: fx.deepseekVal
        )
        #expect(renderedYAML.contains("version: 1"))
        #expect(renderedYAML.contains("OTHER_REF: keep_val"))
        #expect(renderedYAML.contains("records:"))

        let orchestrator = fx.makeOrchestrator()
        let adapter = DeepSeekHarnessAdapter(environmentPaths: fx.envPaths)

        let applied = try adapter.applyAtomicallyWithBackup(context: orchestrator.makeContext())
        #expect(applied.status == "applied")
        #expect(applied.writtenFiles.count == 3)
        for path in applied.writtenFiles {
            #expect(try fx.posixMode(of: URL(fileURLWithPath: path)) == 0o600)
        }

        let writtenPatch = try String(contentsOf: patchURL, encoding: .utf8)
        #expect(writtenPatch.contains("id: custom-plugin-entry"))
        #expect(writtenPatch.contains("@deepseek-ai/dsh-llm-deepseek-api-key"))
        #expect(writtenPatch.contains("reasoningEffort: high"))
        #expect(writtenPatch.contains("contextWindow: 1048576"))
        #expect(writtenPatch.contains("retryPolicy:"))
        #expect(writtenPatch.contains("EMPTY_RESPONSE"))
        #expect(writtenPatch.contains("systemPromptUpdate: in-history"))
        // Desktop profile did NOT originally contain `agent-default-model`, so adapter must NOT inject it
        #expect(!writtenPatch.contains("agent-default-model"))

        // Non-desktop profile (`web`) DOES receive `agent-default-model` alongside full `llm-deepseek`
        let writtenWebPatch = try String(contentsOf: webPatchURL, encoding: .utf8)
        #expect(writtenWebPatch.contains("agent-default-model"))
        #expect(writtenWebPatch.contains("retryPolicy:"))

        #expect(try adapter.applyAtomicallyWithBackup(context: orchestrator.makeContext()).status == "no_change")

        try FileManager.default.createDirectory(at: fx.envPaths.claudeHome, withIntermediateDirectories: true)
        let claudePlan = try ClaudeCodeAdapter(environmentPaths: fx.envPaths).planDiff(context: orchestrator.makeContext())
        if let claudePath = claudePlan.files.first?.path {
            try Data("malformed-json-{".utf8).write(to: URL(fileURLWithPath: claudePath))
        }
        let batchResults = orchestrator.apply(targets: [.claudeCode, .deepSeekHarness], onlyInstalled: true)
        #expect(batchResults.count == 2)
        #expect(batchResults[0].status == "failed")
        #expect(batchResults[1].status == "no_change")
    }

    @Test("Model whitelist sync preserves manual same-origin Codex key while explicit apply overwrites")
    func verifyModelSyncPreservesManualCodexKey() throws {
        let fx = try IsolatedAdapterSandbox()
        defer { fx.cleanup() }

        try FileManager.default.createDirectory(at: fx.envPaths.codexHome, withIntermediateDirectories: true)
        let orchestrator = fx.makeOrchestrator()
        let vaultKey = try #require(orchestrator.makeContext().key(forGroupSlug: "codex"))
        let manualKey = SyntheticTestFixture.key("manual")
        let configURL = fx.envPaths.codexHome.appendingPathComponent("config.toml")

        let sameOriginTOML = """
        model_provider = "gflab"
        model_catalog_json = "\(fx.envPaths.codexMergedCatalog.path)"

        [model_providers.gflab]
        name = "gflab"
        base_url = "https://gateway.medopl.com/v1"
        wire_api = "responses"
        experimental_bearer_token = "\(manualKey)"
        requires_openai_auth = true
        """ + "\n"
        try Data(sameOriginTOML.utf8).write(to: configURL)
        try FileManager.default.setAttributes([.posixPermissions: 0o600], ofItemAtPath: configURL.path)

        var state = fx.metadataStore.load()
        state.pendingModelChanges = [
            GatewayModelWhitelistDiff(
                groupSlug: "codex",
                groupDisplayName: "Codex",
                addedModels: ["gpt-6.3-astra"],
                removedModels: [],
                previousModels: ["gpt-6.2-sol"],
                currentModels: ["gpt-6.2-sol", "gpt-6.3-astra"],
                affectedTargets: [.codex]
            )
        ]
        try fx.metadataStore.save(state)

        // Whitelist sync preserves manual same-origin key and clears pendingModelChanges
        let syncResults = orchestrator.syncAffectedAgentsForPendingModelChanges()
        #expect(syncResults.count == 1)
        #expect(syncResults[0].status == "no_change")
        let afterSync = try TOMLTable(string: String(contentsOf: configURL, encoding: .utf8))
        #expect(afterSync["model_providers"]?.tomlValue.table?["gflab"]?.tomlValue.table?["experimental_bearer_token"]?.tomlValue.string == manualKey)
        #expect(fx.metadataStore.load().pendingModelChanges.isEmpty)

        // Explicit apply (preserveExistingTargetKeys == false) writes vault key
        let explicitResults = orchestrator.apply(targets: [.codex], onlyInstalled: true)
        #expect(explicitResults.count == 1)
        #expect(explicitResults[0].status == "applied")
        let afterExplicit = try TOMLTable(string: String(contentsOf: configURL, encoding: .utf8))
        #expect(afterExplicit["model_providers"]?.tomlValue.table?["gflab"]?.tomlValue.table?["experimental_bearer_token"]?.tomlValue.string == vaultKey)

        // Different base_url does NOT preserve foreign token during model sync
        let differentOriginTOML = """
        model_provider = "gflab"

        [model_providers.gflab]
        name = "gflab"
        base_url = "https://other.example.org/v1"
        wire_api = "responses"
        experimental_bearer_token = "\(manualKey)"
        requires_openai_auth = true
        """
        try Data(differentOriginTOML.utf8).write(to: configURL)
        var state2 = fx.metadataStore.load()
        state2.pendingModelChanges = [
            GatewayModelWhitelistDiff(
                groupSlug: "codex",
                groupDisplayName: "Codex",
                addedModels: ["gpt-6.3-astra"],
                removedModels: [],
                previousModels: [],
                currentModels: ["gpt-6.3-astra"],
                affectedTargets: [.codex]
            )
        ]
        try fx.metadataStore.save(state2)

        let diffOriginSync = orchestrator.syncAffectedAgentsForPendingModelChanges()
        #expect(diffOriginSync.count == 1)
        #expect(diffOriginSync[0].status == "applied")
        let afterDiffOrigin = try TOMLTable(string: String(contentsOf: configURL, encoding: .utf8))
        #expect(afterDiffOrigin["model_providers"]?.tomlValue.table?["gflab"]?.tomlValue.table?["experimental_bearer_token"]?.tomlValue.string == vaultKey)
    }
}
