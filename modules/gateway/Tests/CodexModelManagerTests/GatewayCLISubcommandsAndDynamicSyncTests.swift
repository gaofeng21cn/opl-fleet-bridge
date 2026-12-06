@testable import CodexModelCore
import Foundation
import Testing

@Suite("CodexModelSync Gateway/Agents CLI & Dynamic Whitelist Sync")
struct GatewayCLISubcommandsAndDynamicSyncTests {
    @Test("CLI gateway login/status/groups/models and agents plan/apply/doctor/rollback + Phase 3 dynamic model whitelist propagation")
    func cliEndToEndAndDynamicModelSync() throws {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent(
            "opl-cli-e2e-\(UUID().uuidString)",
            isDirectory: true
        )
        defer { try? FileManager.default.removeItem(at: root) }

        let home = root.appendingPathComponent("home", isDirectory: true)
        let binDir = root.appendingPathComponent("bin", isDirectory: true)
        try FileManager.default.createDirectory(at: home.appendingPathComponent(".claude"), withIntermediateDirectories: true)
        try FileManager.default.createDirectory(at: home.appendingPathComponent(".dsh/profiles/desktop"), withIntermediateDirectories: true)
        try FileManager.default.createDirectory(at: home.appendingPathComponent(".crommacode"), withIntermediateDirectories: true)
        try FileManager.default.createDirectory(at: home.appendingPathComponent(".codex"), withIntermediateDirectories: true)
        try FileManager.default.createDirectory(at: binDir, withIntermediateDirectories: true)

        // Mock codex runtime so legacy `sync` also runs cleanly in the same sandbox.
        let mockCodex = binDir.appendingPathComponent("codex")
        let codexScript = """
        #!/bin/sh
        if [ "$1" = "--version" ]; then
          echo "codex-cli 1.0.0"
        else
          echo '{"models":[{"slug":"gpt-official","priority":1,"context_window":200000,"max_context_window":200000,"input_modalities":["text"]}]}'
        fi
        """
        try Data(codexScript.utf8).write(to: mockCodex)
        try FileManager.default.setAttributes([.posixPermissions: 0o755], ofItemAtPath: mockCodex.path)

        let configURL = root.appendingPathComponent("config.json")
        let appConfig = AppConfiguration(
            codexRuntimePath: mockCodex.path,
            customSourcePath: home.appendingPathComponent(".codex/custom-models.json").path,
            mergedCatalogPath: home.appendingPathComponent(".codex/models.json").path,
            syncLogPath: root.appendingPathComponent("sync.jsonl").path,
            errorLogPath: root.appendingPathComponent("sync.error.log").path,
            launchAgentPlistPath: root.appendingPathComponent("sync.plist").path,
            launchAgentLabel: "com.onepersonlab.codex-model-manager.sync",
            backupDirectoryPath: root.appendingPathComponent("Backups").path,
            codexHomePath: home.appendingPathComponent(".codex").path,
            useBundledCatalog: true
        )
        try appConfig.save(to: configURL)

        let envPaths = AgentEnvironmentPaths(
            homeDirectory: home,
            codexHome: home.appendingPathComponent(".codex"),
            codexCustomSource: home.appendingPathComponent(".codex/custom-models.json"),
            codexMergedCatalog: home.appendingPathComponent(".codex/models.json"),
            codexRuntime: mockCodex,
            backupRootDirectory: root.appendingPathComponent("Backups/Agents"),
            executableSearchPaths: [binDir]
        )

        let secretStore = InMemorySecretStore()
        final class MutableProbeState: @unchecked Sendable {
            let lock = NSLock()
            var geminiUpstreamModels = ["gemini-4-neon"]
            var keyMutationAttempts = 0
        }
        let probeState = MutableProbeState()

        let transport = MockGatewayTransport { req in
            let path = req.url!.path
            switch (req.httpMethod ?? "GET", path) {
            case ("POST", "/api/v1/auth/login"):
                return (200, ["code": 0, "data": ["access_token": "acc-cli", "refresh_token": "ref-cli"]])
            case ("GET", "/api/v1/user/profile"):
                return (200, ["code": 0, "data": ["email": "cli@example.org", "username": "CLI User", "balance": 88.0]])
            case ("GET", "/api/v1/usage/dashboard/stats"):
                return (200, ["code": 0, "data": ["today_tokens": 1200, "total_tokens": 50000]])
            case ("GET", "/api/v1/groups/available"):
                return (200, ["code": 0, "data": ["groups": [
                    ["id": 1, "name": "DeepSeek"],
                    ["id": 2, "name": "Codex"],
                    ["id": 3, "name": "Claude"],
                    ["id": 4, "name": "Gemini"]
                ]]])
            case ("GET", "/api/v1/keys"):
                return (200, ["code": 0, "data": ["keys": []]])
            case ("POST", "/api/v1/keys"), ("PUT", _):
                probeState.lock.lock()
                probeState.keyMutationAttempts += 1
                let count = probeState.keyMutationAttempts
                probeState.lock.unlock()
                return (200, ["code": 0, "data": [
                    "id": count,
                    "name": "cli-key-\(count)",
                    "key": SyntheticTestFixture.key("cli00\(count)"),
                    "status": "active",
                    "group_id": count
                ]])
            case ("GET", "/v1beta/models"):
                probeState.lock.lock()
                let models = probeState.geminiUpstreamModels.map { ["name": "models/\($0)"] }
                probeState.lock.unlock()
                return (200, ["models": models])
            case ("GET", "/v1/models"):
                return (200, ["data": [["id": "deepseek-flash"], ["id": "gpt-6.2-sol"]]])
            default:
                return (404, ["code": 404])
            }
        }

        let deps = GatewayCommandDependencies(
            secretStore: secretStore,
            transport: transport,
            environmentPathsOverride: envPaths,
            environment: [:],
            stdinReader: { "cli-stdin-password-never-stored" }
        )

        func runJSON(_ cliArgs: [String]) throws -> [String: Any] {
            let out = try CatalogCommand.run(["--config", configURL.path, "--json"] + cliArgs, dependencies: deps)
            let rawText = String(decoding: out, as: UTF8.self)
            #expect(!rawText.contains("001122334455"))
            #expect(!rawText.contains("cli-stdin-password"))
            let parsed = try JSONSerialization.jsonObject(with: out)
            guard let dict = parsed as? [String: Any] else {
                Issue.record("Expected JSON dictionary from CLI")
                throw CatalogCommandError.invalidArguments("Expected JSON dictionary")
            }
            return dict
        }

        // 1. `gateway login` via `--password-stdin`
        let loginRes = try runJSON(["gateway", "login", "--email", "cli@example.org", "--password-stdin"])
        #expect(loginRes["schema"] as? String == "opl_gateway.cli.v1")
        #expect(loginRes["signed_in"] as? Bool == true)
        #expect(loginRes["managed_keys_count"] as? Int == 4)

        // 2. `gateway status`, `gateway groups`, `gateway models`
        let statusRes = try runJSON(["gateway", "status"])
        #expect((statusRes["account"] as? [String: Any])?["email"] as? String == "cli@example.org")

        let groupsRes = try runJSON(["gateway", "groups"])
        let groupRows = try #require(groupsRes["groups"] as? [[String: Any]])
        #expect(groupRows.contains { ($0["slug"] as? String) == "gemini" && ($0["key_configured"] as? Bool) == true })

        // 3. `agents plan --all` & `agents apply --all --only-installed`
        let planRes = try runJSON(["agents", "plan", "--all"])
        let planTargets = try #require(planRes["targets"] as? [[String: Any]])
        #expect(planTargets.count == 5)

        let applyRes = try runJSON(["agents", "apply", "--all", "--only-installed"])
        #expect(applyRes["status"] as? String == "ok")

        let doctorRes = try runJSON(["agents", "doctor", "--target", "crommacode"])
        #expect(doctorRes["status"] as? String == "ok")

        // 4. Phase 3 Dynamic Model Whitelist Change via LaunchAgent implicit sync!
        // Upstream Gemini adds `gemini-4.5-pro`!
        let mutationsBeforeScheduledSync = probeState.keyMutationAttempts
        probeState.lock.lock()
        probeState.geminiUpstreamModels = ["gemini-4-neon", "gemini-4.5-pro"]
        probeState.lock.unlock()

        // Implicit LaunchAgent invocation (`CodexModelSync --config <path>`) preserves legacy sync record output
        // AND passively detects model whitelist diff WITHOUT rotating or creating any keys!
        let scheduledOut = try CatalogCommand.run(["--config", configURL.path], dependencies: deps)
        let syncRecord = try #require(JSONSerialization.jsonObject(with: scheduledOut) as? [String: Any])
        let recordStatus = try #require(syncRecord["status"] as? String)
        #expect(["updated", "no_change"].contains(recordStatus))
        #expect(probeState.keyMutationAttempts == mutationsBeforeScheduledSync)

        // Status now surfaces `pending_model_changes` for Gemini (`+gemini-4.5-pro`)!
        let statusAfterProbe = try runJSON(["gateway", "status"])
        let pending = try #require(statusAfterProbe["pending_model_changes"] as? [[String: Any]])
        #expect(pending.count == 1)
        #expect(pending.first?["group"] as? String == "gemini")
        #expect(pending.first?["added_models"] as? [String] == ["gemini-4.5-pro"])

        // 1-click sync affected agents propagates `gemini-4.5-pro` into `agy-opl-gateway` & `CrommaCode` and clears banner!
        let syncChangesRes = try runJSON(["agents", "apply", "--sync-model-changes"])
        #expect(syncChangesRes["status"] as? String == "ok")

        let wrapperText = try String(
            contentsOf: home.appendingPathComponent(".crommacode/bin/agy-opl-gateway"),
            encoding: .utf8
        )
        #expect(wrapperText.contains("\"gemini-4.5-pro\""))

        let crommaProviders = try #require(
            JSONSerialization.jsonObject(
                with: Data(contentsOf: home.appendingPathComponent(".crommacode/agents/providers.json"))
            ) as? [String: Any]
        )
        let crommaInstances = try #require(crommaProviders["instances"] as? [[String: Any]])
        #expect(crommaInstances.contains { ($0["id"] as? String) == "antigravity-opl-gateway" && ($0["kind"] as? String) == "vendor" })

        let crommaModelProviders = try #require(
            JSONSerialization.jsonObject(
                with: Data(contentsOf: home.appendingPathComponent(".crommacode/model-providers.json"))
            ) as? [String: Any]
        )
        #expect(crommaModelProviders["version"] as? Int == 1)
        let crommaAccounts = try #require(crommaModelProviders["accounts"] as? [[String: Any]])
        #expect(crommaAccounts.contains { ($0["id"] as? String) == "opl-gateway-deepseek" })
        #expect(FileManager.default.fileExists(
            atPath: home.appendingPathComponent(".crommacode/keys/account.opl-gateway-deepseek.dsh.key").path
        ))

        let statusCleared = try runJSON(["gateway", "status"])
        #expect((statusCleared["pending_model_changes"] as? [Any])?.isEmpty == true)

        // 5. Rollback via CLI (`agents rollback --target claude`)
        let rollbackRes = try runJSON(["agents", "rollback", "--target", "claude"])
        #expect(rollbackRes["status"] as? String == "ok")
    }

    @Test("AgentEnvironmentPaths & GatewayAgentCommand respect HOME env override and --home flag for complete host isolation")
    func respectsHomeEnvironmentAndExplicitHomeFlag() throws {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent(
            "opl-home-iso-\(UUID().uuidString)",
            isDirectory: true
        )
        defer { try? FileManager.default.removeItem(at: root) }

        let envHome = root.appendingPathComponent("env-home", isDirectory: true)
        let explicitHome = root.appendingPathComponent("flag-home", isDirectory: true)
        try FileManager.default.createDirectory(at: envHome, withIntermediateDirectories: true)
        try FileManager.default.createDirectory(at: explicitHome, withIntermediateDirectories: true)

        let cfgURL = root.appendingPathComponent("config.json")
        let cfg = AppConfiguration(
            codexRuntimePath: "/usr/bin/true",
            customSourcePath: "~/.codex/custom-models.json",
            mergedCatalogPath: "~/.codex/models.json",
            syncLogPath: root.appendingPathComponent("sync.jsonl").path,
            errorLogPath: root.appendingPathComponent("sync.error.log").path,
            launchAgentPlistPath: root.appendingPathComponent("sync.plist").path,
            launchAgentLabel: "com.onepersonlab.codex-model-manager.sync",
            backupDirectoryPath: root.appendingPathComponent("Backups").path,
            codexHomePath: "~/.codex"
        )
        try cfg.save(to: cfgURL)

        let secretStore = InMemorySecretStore()
        for group in ["codex", "claude", "deepseek", "gemini"] {
            try secretStore.writeGroupKey(SyntheticTestFixture.key(group), for: group)
        }
        let realHomePath = FileManager.default.homeDirectoryForCurrentUser.path

        func decodeDict(_ data: Data) throws -> [String: Any] {
            let parsed = try JSONSerialization.jsonObject(with: data)
            guard let dict = parsed as? [String: Any] else {
                Issue.record("Expected JSON dictionary")
                throw CatalogCommandError.invalidArguments("Expected JSON dictionary")
            }
            return dict
        }

        // 1. HOME env override without environmentPathsOverride
        let envDeps = GatewayCommandDependencies(
            secretStore: secretStore,
            transport: MockGatewayTransport { _ in (200, [:]) },
            environmentPathsOverride: nil,
            environment: ["HOME": envHome.path]
        )
        let envPlanData = try CatalogCommand.run(
            ["--config", cfgURL.path, "--json", "agents", "plan", "--all"],
            dependencies: envDeps
        )
        let envPlan = try decodeDict(envPlanData)
        let envTargets = try #require(envPlan["targets"] as? [[String: Any]])
        #expect(envTargets.count == 5)
        for target in envTargets {
            let files = (target["files"] as? [[String: Any]]) ?? []
            #expect(!files.isEmpty)
            for file in files {
                let path = try #require(file["path"] as? String)
                #expect(path.hasPrefix(envHome.path))
                #expect(!path.hasPrefix(realHomePath + "/."))
            }
        }

        // 2. Explicit `--home` flag overrides both HOME env and real user home
        let flagPlanData = try CatalogCommand.run(
            ["--config", cfgURL.path, "--home", explicitHome.path, "--json", "agents", "plan", "--all"],
            dependencies: envDeps
        )
        let flagPlan = try decodeDict(flagPlanData)
        let flagTargets = try #require(flagPlan["targets"] as? [[String: Any]])
        #expect(flagTargets.count == 5)
        for target in flagTargets {
            let files = (target["files"] as? [[String: Any]]) ?? []
            #expect(!files.isEmpty)
            for file in files {
                let path = try #require(file["path"] as? String)
                #expect(path.hasPrefix(explicitHome.path))
                #expect(!path.hasPrefix(envHome.path))
                #expect(!path.hasPrefix(realHomePath + "/."))
            }
        }
    }
}
