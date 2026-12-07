import Foundation

public struct GatewayCommandDependencies: Sendable {
    public var secretStore: GatewaySecretStore
    public var transport: GatewayHTTPTransport
    public var environmentPathsOverride: AgentEnvironmentPaths?
    public var environment: [String: String]
    public var stdinReader: @Sendable () -> String?
    private let usesCustomSecretStore: Bool

    public init(
        secretStore: GatewaySecretStore? = nil,
        transport: GatewayHTTPTransport = URLSessionGatewayTransport(),
        environmentPathsOverride: AgentEnvironmentPaths? = nil,
        environment: [String: String] = ProcessInfo.processInfo.environment,
        stdinReader: @escaping @Sendable () -> String? = {
            let data = FileHandle.standardInput.readDataToEndOfFile()
            guard !data.isEmpty, let str = String(data: data, encoding: .utf8) else { return nil }
            return str.trimmingCharacters(in: .newlines)
        }
    ) {
        self.usesCustomSecretStore = secretStore != nil
        self.secretStore = secretStore ?? FileBackedGatewaySecretStore.defaultStore()
        self.transport = transport
        self.environmentPathsOverride = environmentPathsOverride
        self.environment = environment
        self.stdinReader = stdinReader
    }

    func resolvedSecretStore(forGatewayStateURL gatewayStateURL: URL) -> GatewaySecretStore {
        usesCustomSecretStore
            ? secretStore
            : FileBackedGatewaySecretStore.defaultStore(forConfigurationURL: gatewayStateURL)
    }
}

public enum GatewayAgentCommand {
    public static let cliSchema = "opl_gateway.cli.v1"

    public static func run(
        domain: String,
        arguments: [String],
        configurationURL: URL,
        jsonOutput: Bool,
        dependencies: GatewayCommandDependencies = GatewayCommandDependencies()
    ) throws -> Data {
        // Bridge async control-plane & probe operations synchronously for the CLI process.
        let box = ResultBox<Data>()
        let semaphore = DispatchSemaphore(value: 0)
        Task.detached(priority: .userInitiated) {
            do {
                let output = try await runAsync(
                    domain: domain,
                    arguments: arguments,
                    configurationURL: configurationURL,
                    jsonOutput: jsonOutput,
                    dependencies: dependencies
                )
                box.set(.success(output))
            } catch {
                box.set(.failure(error))
            }
            semaphore.signal()
        }
        semaphore.wait()
        return try box.get()
    }

    public static func runAsync(
        domain: String,
        arguments: [String],
        configurationURL: URL,
        jsonOutput: Bool,
        dependencies: GatewayCommandDependencies = GatewayCommandDependencies()
    ) async throws -> Data {
        var args = arguments
        var gatewayStateURL = GatewayMetadataState.defaultURL(forConfigurationURL: configurationURL)
        if let idx = args.firstIndex(of: "--gateway-state") {
            guard args.indices.contains(idx + 1) else {
                throw CatalogCommandError.invalidArguments("--gateway-state requires a path")
            }
            gatewayStateURL = URL(fileURLWithPath: args[idx + 1])
            args.removeSubrange(idx...(idx + 1))
        }

        var explicitHome: URL?
        if let idx = args.firstIndex(of: "--home") {
            guard args.indices.contains(idx + 1) else {
                throw CatalogCommandError.invalidArguments("--home requires an absolute path")
            }
            let rawHome = args[idx + 1].trimmingCharacters(in: .whitespacesAndNewlines)
            guard rawHome.hasPrefix("/") else {
                throw CatalogCommandError.invalidArguments("--home requires an absolute path")
            }
            explicitHome = URL(fileURLWithPath: rawHome, isDirectory: true)
            args.removeSubrange(idx...(idx + 1))
        }

        let resolvedHome = explicitHome ?? AgentEnvironmentPaths.resolvedHomeDirectory(environment: dependencies.environment)

        let resolvedSecretStore = dependencies.resolvedSecretStore(forGatewayStateURL: gatewayStateURL)
        let metadataStore = GatewayMetadataStore(fileURL: gatewayStateURL)
        let coordinator = OPLGatewayCoordinator(
            secretStore: resolvedSecretStore,
            metadataStore: metadataStore,
            transport: dependencies.transport
        )
        let envPaths = dependencies.environmentPathsOverride
            ?? AgentEnvironmentPaths.from(configurationURL: configurationURL, homeDirectory: resolvedHome)
        let orchestrator = AgentDistributionOrchestrator(
            environmentPaths: envPaths,
            secretStore: resolvedSecretStore,
            metadataStore: metadataStore,
            transport: dependencies.transport
        )

        switch domain {
        case "gateway":
            return try await handleGateway(
                args: args,
                coordinator: coordinator,
                jsonOutput: jsonOutput,
                dependencies: dependencies
            )
        case "agents":
            return try await handleAgents(
                args: args,
                orchestrator: orchestrator,
                metadataStore: metadataStore,
                jsonOutput: jsonOutput
            )
        default:
            throw CatalogCommandError.invalidArguments("Unknown command domain: \(domain)")
        }
    }

    /// Lightweight read-only model discovery hook invoked during scheduled LaunchAgent runs.
    /// Strictly forbidden from rotating or overwriting any API key or agent config file; fails open silently when offline.
    public static func runPassiveBackgroundModelProbeIfConfigured(
        configurationURL: URL,
        dependencies: GatewayCommandDependencies = GatewayCommandDependencies()
    ) {
        if dependencies.environment["OPL_GATEWAY_SKIP_BACKGROUND_PROBE"] == "1" {
            return
        }
        let stateURL = GatewayMetadataState.defaultURL(forConfigurationURL: configurationURL)
        guard FileManager.default.fileExists(atPath: stateURL.path) else {
            return
        }
        let metadataStore = GatewayMetadataStore(fileURL: stateURL)
        let state = metadataStore.load()
        guard !state.managedGroupKeys.isEmpty else {
            return
        }
        let coordinator = OPLGatewayCoordinator(
            secretStore: dependencies.secretStore,
            metadataStore: metadataStore,
            transport: dependencies.transport
        )
        let semaphore = DispatchSemaphore(value: 0)
        Task.detached(priority: .utility) {
            _ = await coordinator.probeAllConfiguredGroups(recordDiffBanner: true)
            semaphore.signal()
        }
        _ = semaphore.wait(timeout: .now() + 20)
    }

    // MARK: - `gateway` Subcommands

    private static func handleGateway(
        args: [String],
        coordinator: OPLGatewayCoordinator,
        jsonOutput: Bool,
        dependencies: GatewayCommandDependencies
    ) async throws -> Data {
        var remaining = args
        let subcommand = remaining.isEmpty ? "status" : remaining.removeFirst()

        switch subcommand {
        case "login":
            var email: String?
            var baseURL: String?
            var passwordEnvName = "OPL_GATEWAY_PASSWORD"
            var useStdin = false
            var claimAll = true
            var probeModels = true

            while !remaining.isEmpty {
                let flag = remaining.removeFirst()
                switch flag {
                case "--email":
                    guard !remaining.isEmpty else {
                        throw CatalogCommandError.invalidArguments("--email requires an email address")
                    }
                    email = remaining.removeFirst()
                case "--base-url":
                    guard !remaining.isEmpty else {
                        throw CatalogCommandError.invalidArguments("--base-url requires a URL")
                    }
                    baseURL = remaining.removeFirst()
                case "--password-env":
                    guard !remaining.isEmpty else {
                        throw CatalogCommandError.invalidArguments("--password-env requires a variable name")
                    }
                    passwordEnvName = remaining.removeFirst()
                case "--password-stdin":
                    useStdin = true
                case "--no-claim":
                    claimAll = false
                case "--no-probe":
                    probeModels = false
                default:
                    throw CatalogCommandError.invalidArguments("Unknown option for gateway login: \(flag)")
                }
            }

            let resolvedEmail = email ?? dependencies.environment["OPL_GATEWAY_EMAIL"]
            guard let cleanEmail = resolvedEmail?.trimmingCharacters(in: .whitespacesAndNewlines), !cleanEmail.isEmpty else {
                throw CatalogCommandError.invalidArguments("gateway login requires --email <email> (or OPL_GATEWAY_EMAIL)")
            }

            let resolvedPassword: String?
            if useStdin {
                resolvedPassword = dependencies.stdinReader()
            } else if let envPwd = dependencies.environment[passwordEnvName], !envPwd.isEmpty {
                resolvedPassword = envPwd
            } else {
                resolvedPassword = dependencies.stdinReader()
            }
            guard let password = resolvedPassword, !password.isEmpty else {
                throw CatalogCommandError.invalidArguments(
                    "gateway login requires password via \(passwordEnvName) env var or --password-stdin"
                )
            }

            let state = try await coordinator.login(
                email: cleanEmail,
                password: password,
                controlBaseURL: baseURL,
                claimAllGroups: claimAll,
                probeModelsAfterLogin: probeModels
            )
            let payload: [String: Any] = [
                "schema": cliSchema,
                "operation": "gateway.login",
                "status": "ok",
                "signed_in": true,
                "account": accountJSON(from: state.account),
                "available_groups_count": state.availableGroups.count,
                "managed_keys_count": state.managedGroupKeys.count,
                "groups": groupsArrayJSON(from: state)
            ]
            return try renderOutput(
                payload,
                jsonOutput: jsonOutput,
                humanSummary: "已登录 OPL Gateway（\(state.account?.profile.email ?? cleanEmail)），就绪分组密钥：\(state.managedGroupKeys.count) 个。"
            )

        case "logout":
            let clearKeys = remaining.contains("--clear-keys")
            let state = try await coordinator.logout(clearGroupKeysFromVault: clearKeys)
            let payload: [String: Any] = [
                "schema": cliSchema,
                "operation": "gateway.logout",
                "status": "ok",
                "signed_in": false,
                "retained_group_keys": state.managedGroupKeys.count
            ]
            return try renderOutput(payload, jsonOutput: jsonOutput, humanSummary: "已注销 OPL Gateway 登录会话。")

        case "status":
            let shouldRefresh = remaining.contains("--refresh")
            var state = coordinator.currentState()
            if shouldRefresh && coordinator.isSignedIn() {
                state = (try? await coordinator.refreshAccountAndGroups()) ?? state
            }
            let signedIn = coordinator.isSignedIn()
            let payload: [String: Any] = [
                "schema": cliSchema,
                "operation": "gateway.status",
                "status": "ok",
                "signed_in": signedIn,
                "control_base_url": state.controlBaseURL,
                "inference_origin": state.inferenceOrigin,
                "host_identifier": state.hostIdentifier,
                "account": accountJSON(from: state.account),
                "available_groups_count": state.availableGroups.count,
                "managed_keys_count": state.managedGroupKeys.count,
                "cached_model_groups_count": state.modelCache.count,
                "pending_model_changes": pendingChangesJSON(from: state.pendingModelChanges)
            ]
            let accountLabel = state.account?.profile.email ?? (signedIn ? "已登录" : "未登录")
            return try renderOutput(
                payload,
                jsonOutput: jsonOutput,
                humanSummary: "OPL Gateway 状态：\(accountLabel)｜分组密钥 \(state.managedGroupKeys.count) 个｜待同步模型变更 \(state.pendingModelChanges.count) 项"
            )

        case "groups":
            var claimSlug: String?
            var claimAll = false
            var forceCreate = false
            var refreshFirst = false

            while !remaining.isEmpty {
                let flag = remaining.removeFirst()
                switch flag {
                case "--claim":
                    guard !remaining.isEmpty else {
                        throw CatalogCommandError.invalidArguments("--claim requires <group> or all")
                    }
                    let val = remaining.removeFirst()
                    if val == "all" { claimAll = true } else { claimSlug = val }
                case "--claim-all":
                    claimAll = true
                case "--create-new":
                    forceCreate = true
                case "--refresh":
                    refreshFirst = true
                default:
                    throw CatalogCommandError.invalidArguments("Unknown option for gateway groups: \(flag)")
                }
            }

            if refreshFirst {
                _ = try await coordinator.refreshAccountAndGroups()
            }
            if claimAll {
                _ = try await coordinator.claimOrCreateAllAuthorizedGroupKeys()
            } else if let claimSlug {
                _ = try await coordinator.claimOrCreateGroupKey(
                    groupSlug: claimSlug,
                    adoptExistingInGroup: !forceCreate,
                    forceCreateNew: forceCreate
                )
            }
            let state = coordinator.currentState()
            let groupsList = groupsArrayJSON(from: state)
            let payload: [String: Any] = [
                "schema": cliSchema,
                "operation": "gateway.groups",
                "status": "ok",
                "groups": groupsList
            ]
            let lines = groupsList.map { item -> String in
                let slug = item["slug"] as? String ?? "?"
                let label = item["label"] as? String ?? slug
                let masked = item["masked_key"] as? String ?? "未配置"
                return "- \(label) (\(slug)): \(masked)"
            }
            return try renderOutput(
                payload,
                jsonOutput: jsonOutput,
                humanSummary: (["OPL Gateway 协议分组（\(groupsList.count)）："] + lines).joined(separator: "\n")
            )

        case "models":
            var targetGroup: String?
            var refresh = false
            while !remaining.isEmpty {
                let flag = remaining.removeFirst()
                switch flag {
                case "--group":
                    guard !remaining.isEmpty else {
                        throw CatalogCommandError.invalidArguments("--group requires a group slug")
                    }
                    targetGroup = remaining.removeFirst()
                case "--refresh":
                    refresh = true
                default:
                    throw CatalogCommandError.invalidArguments("Unknown option for gateway models: \(flag)")
                }
            }

            var diffs: [GatewayModelWhitelistDiff] = []
            if refresh {
                if let targetGroup {
                    let res = await coordinator.probeGroupModels(groupSlug: targetGroup, recordDiffBanner: true)
                    if let diff = res.diff, diff.hasChanges { diffs.append(diff) }
                } else {
                    let res = await coordinator.probeAllConfiguredGroups(recordDiffBanner: true)
                    diffs = res.diffs
                }
            }

            let state = coordinator.currentState()
            let slugsToShow: [String]
            if let targetGroup {
                slugsToShow = [GatewayGroupCatalog.descriptor(forSlugOrLabel: targetGroup).slug]
            } else {
                let allKnown = GatewayGroupCatalog.knownGroups.map(\.slug)
                let extra = state.availableGroups.map(\.slug).filter { !allKnown.contains($0) }
                slugsToShow = allKnown + extra
            }

            let formatter = ISO8601DateFormatter()
            let catalogJSON: [[String: Any]] = slugsToShow.map { slug in
                let descriptor = GatewayGroupCatalog.descriptor(forSlugOrLabel: slug)
                let cache = state.modelCache[slug]
                var row: [String: Any] = [
                    "group": slug,
                    "display_name": descriptor.displayName,
                    "discovery_kind": descriptor.discoveryKind.rawValue,
                    "models": state.effectiveModels(forGroupSlug: slug),
                    "source": cache != nil ? "probed_cache" : "defaults"
                ]
                if let cache {
                    row["probed_at"] = formatter.string(from: cache.probedAt)
                    row["endpoint"] = cache.endpoint
                    if let lastError = cache.lastError {
                        row["last_error"] = lastError
                    }
                }
                return row
            }

            let payload: [String: Any] = [
                "schema": cliSchema,
                "operation": "gateway.models",
                "status": "ok",
                "catalogs": catalogJSON,
                "detected_changes": pendingChangesJSON(from: diffs.isEmpty ? state.pendingModelChanges : diffs)
            ]
            let lines = catalogJSON.map { row -> String in
                let name = row["display_name"] as? String ?? ""
                let models = (row["models"] as? [String] ?? []).joined(separator: ", ")
                return "- \(name): \(models.isEmpty ? "（无）" : models)"
            }
            return try renderOutput(
                payload,
                jsonOutput: jsonOutput,
                humanSummary: (["OPL Gateway 分组可用模型："] + lines).joined(separator: "\n")
            )

        case "help", "--help":
            let payload: [String: Any] = [
                "schema": cliSchema,
                "operation": "gateway.help",
                "status": "help",
                "subcommands": ["login", "logout", "status", "groups", "models"]
            ]
            return try renderOutput(
                payload,
                jsonOutput: jsonOutput,
                humanSummary: "Usage: CodexModelSync gateway <login|logout|status|groups|models> [--json]"
            )

        default:
            throw CatalogCommandError.invalidArguments("Unknown gateway subcommand: \(subcommand)")
        }
    }

    // MARK: - `agents` Subcommands

    private static func handleAgents(
        args: [String],
        orchestrator: AgentDistributionOrchestrator,
        metadataStore: GatewayMetadataStore,
        jsonOutput: Bool
    ) async throws -> Data {
        var remaining = args
        let subcommand = remaining.isEmpty ? "plan" : remaining.removeFirst()

        if subcommand == "help" || subcommand == "--help" {
            let payload: [String: Any] = [
                "schema": cliSchema,
                "operation": "agents.help",
                "status": "help",
                "subcommands": ["plan", "apply", "doctor", "rollback"],
                "targets": AgentTargetID.allCases.map(\.rawValue)
            ]
            return try renderOutput(
                payload,
                jsonOutput: jsonOutput,
                humanSummary: "Usage: CodexModelSync agents <plan|apply|doctor|rollback> [--target <codex|claude|dsh|crommacode|agy> | --all] [--json]"
            )
        }

        var selectedTargets: [AgentTargetID] = []
        var selectAll = false
        var onlyInstalled = false
        var syncModelChanges = false
        var explicitEnabledToggle: Bool?

        while !remaining.isEmpty {
            let flag = remaining.removeFirst()
            switch flag {
            case "--target":
                guard !remaining.isEmpty else {
                    throw CatalogCommandError.invalidArguments("--target requires a target id")
                }
                let rawTarget = remaining.removeFirst()
                guard let parsed = AgentTargetID.parse(rawTarget) else {
                    throw CatalogCommandError.invalidArguments(
                        "Unknown agent target '\(rawTarget)'; valid targets: \(AgentTargetID.allCases.map(\.rawValue).joined(separator: ", "))"
                    )
                }
                if !selectedTargets.contains(parsed) {
                    selectedTargets.append(parsed)
                }
            case "--all":
                selectAll = true
            case "--dry-run":
                break
            case "--only-installed":
                onlyInstalled = true
            case "--sync-model-changes":
                syncModelChanges = true
            case "--enable":
                explicitEnabledToggle = true
            case "--disable":
                explicitEnabledToggle = false
            default:
                throw CatalogCommandError.invalidArguments("Unknown option for agents \(subcommand): \(flag)")
            }
        }

        let targets: [AgentTargetID]
        if selectAll || selectedTargets.isEmpty {
            if subcommand == "apply" || subcommand == "rollback" {
                guard selectAll || !selectedTargets.isEmpty || syncModelChanges else {
                    throw CatalogCommandError.invalidArguments(
                        "agents \(subcommand) requires --target <id> or --all"
                    )
                }
            }
            targets = selectedTargets.isEmpty ? AgentTargetID.allCases : selectedTargets
        } else {
            targets = selectedTargets
        }

        if let explicitEnabledToggle {
            var state = metadataStore.load()
            for target in targets {
                state.setAgentEnabled(explicitEnabledToggle, for: target)
            }
            try metadataStore.save(state)
        }

        switch subcommand {
        case "plan":
            let installMap = Dictionary(
                uniqueKeysWithValues: orchestrator.detectAll().map { ($0.targetID, $0) }
            )
            let plans = orchestrator.plan(targets: targets)
            var planEntries: [[String: Any]] = []
            var humanLines: [String] = []

            for (idx, item) in plans.enumerated() {
                let targetID = targets[idx]
                let install = installMap[targetID]
                switch item {
                case .success(let diff):
                    planEntries.append([
                        "target": diff.targetID.rawValue,
                        "display_name": diff.targetName,
                        "installed": diff.installed,
                        "routing_mode": install?.routingMode.rawValue ?? "unconfigured",
                        "desired_enabled": diff.desiredEnabled,
                        "required_group": diff.requiredGroupSlug,
                        "masked_key": diff.maskedKeyPreview,
                        "model_whitelist": diff.modelWhitelist,
                        "has_changes": diff.hasChanges,
                        "files": diff.files.map { file in
                            [
                                "path": file.path,
                                "action": file.action,
                                "permissions": file.permissionsOctal,
                                "summary": file.summary
                            ]
                        },
                        "notes": diff.notes
                    ])
                    humanLines.append(
                        "- \(diff.targetName) [\(diff.installed ? "已安装" : "未安装")]: \(diff.hasChanges ? "待变更" : "无变更") (key: \(diff.maskedKeyPreview))"
                    )
                case .failure(let err):
                    let scrubbed = GatewayRedaction.scrubText(err.localizedDescription)
                    planEntries.append([
                        "target": targetID.rawValue,
                        "display_name": targetID.displayName,
                        "installed": install?.installed ?? false,
                        "status": "error",
                        "error": scrubbed
                    ])
                    humanLines.append("- \(targetID.displayName): 规划失败（\(scrubbed)）")
                }
            }

            let payload: [String: Any] = [
                "schema": cliSchema,
                "operation": "agents.plan",
                "status": "ok",
                "targets": planEntries
            ]
            return try renderOutput(
                payload,
                jsonOutput: jsonOutput,
                humanSummary: (["Agent 配置差异预览："] + humanLines).joined(separator: "\n")
            )

        case "apply":
            let results: [AgentApplyResult]
            if syncModelChanges {
                results = orchestrator.syncAffectedAgentsForPendingModelChanges()
            } else {
                results = orchestrator.apply(targets: targets, onlyInstalled: onlyInstalled)
            }
            let resultRows: [[String: Any]] = results.map { res in
                var dict: [String: Any] = [
                    "target": res.targetID.rawValue,
                    "display_name": res.targetID.displayName,
                    "status": res.status,
                    "written_files": res.writtenFiles,
                    "message": res.message
                ]
                if let batch = res.backupBatchID { dict["backup_batch_id"] = batch }
                if let path = res.backupDirectoryPath { dict["backup_directory"] = path }
                return dict
            }
            let anyFailed = results.contains { $0.status == "failed" }
            let payload: [String: Any] = [
                "schema": cliSchema,
                "operation": "agents.apply",
                "status": anyFailed ? "partial_failure" : "ok",
                "results": resultRows
            ]
            let lines = results.map { "- [\($0.targetID.displayName)] \($0.status): \($0.message)" }
            return try renderOutput(
                payload,
                jsonOutput: jsonOutput,
                humanSummary: (["Agent 配置应用结果："] + lines).joined(separator: "\n")
            )

        case "doctor":
            let reports = await orchestrator.doctor(targets: targets)
            let rows: [[String: Any]] = reports.map { rep in
                var dict: [String: Any] = [
                    "target": rep.targetID.rawValue,
                    "display_name": rep.targetID.displayName,
                    "ok": rep.ok,
                    "latency_ms": rep.latencyMs,
                    "endpoint": rep.endpoint,
                    "verified_models": rep.verifiedModels,
                    "message": rep.message
                ]
                if let status = rep.httpStatus { dict["http_status"] = status }
                if let acp = rep.acpConvergenceVerified { dict["acp_convergence_verified"] = acp }
                return dict
            }
            let allOK = reports.allSatisfy(\.ok)
            let payload: [String: Any] = [
                "schema": cliSchema,
                "operation": "agents.doctor",
                "status": allOK ? "ok" : "degraded",
                "reports": rows
            ]
            let lines = reports.map { "- [\($0.targetID.displayName)] \($0.ok ? "PASS" : "FAIL") (\($0.latencyMs) ms): \($0.message)" }
            return try renderOutput(
                payload,
                jsonOutput: jsonOutput,
                humanSummary: (["Agent 连通性体检："] + lines).joined(separator: "\n")
            )

        case "rollback":
            let results = orchestrator.rollback(targets: targets)
            let rows: [[String: Any]] = results.map { res in
                var dict: [String: Any] = [
                    "target": res.targetID.rawValue,
                    "display_name": res.targetID.displayName,
                    "status": res.status,
                    "restored_files": res.restoredFiles,
                    "removed_created_files": res.removedCreatedFiles,
                    "message": res.message
                ]
                if let batch = res.restoredBatchID { dict["restored_batch_id"] = batch }
                return dict
            }
            let payload: [String: Any] = [
                "schema": cliSchema,
                "operation": "agents.rollback",
                "status": results.contains(where: { $0.status == "failed" }) ? "partial_failure" : "ok",
                "results": rows
            ]
            let lines = results.map { "- [\($0.targetID.displayName)] \($0.status): \($0.message)" }
            return try renderOutput(
                payload,
                jsonOutput: jsonOutput,
                humanSummary: (["Agent 备份回滚结果："] + lines).joined(separator: "\n")
            )

        default:
            throw CatalogCommandError.invalidArguments("Unknown agents subcommand: \(subcommand)")
        }
    }

    // MARK: - Formatting Helpers

    private static func accountJSON(from summary: GatewayAccountSummary?) -> Any {
        guard let summary else { return NSNull() }
        let p = summary.profile
        var dict: [String: Any] = [
            "status": p.status,
            "balance_currency": p.balanceCurrency,
            "updated_at": ISO8601DateFormatter().string(from: summary.updatedAt)
        ]
        if let id = p.userId { dict["user_id"] = id }
        if let email = p.email { dict["email"] = email }
        if let name = p.displayName { dict["display_name"] = name }
        if let bal = p.balanceAmount { dict["balance_amount"] = bal }
        if let u = summary.usage {
            var usageDict: [String: Any] = ["currency": u.currency]
            if let tt = u.todayTokens { usageDict["today_tokens"] = tt }
            if let tot = u.totalTokens { usageDict["total_tokens"] = tot }
            if let tc = u.todayCost { usageDict["today_cost"] = tc }
            if let toc = u.totalCost { usageDict["total_cost"] = toc }
            dict["usage"] = usageDict
        }
        return dict
    }

    private static func groupsArrayJSON(from state: GatewayMetadataState) -> [[String: Any]] {
        var slugs: [String] = GatewayGroupCatalog.knownGroups.map(\.slug)
        for avail in state.availableGroups where !slugs.contains(avail.slug) {
            slugs.append(avail.slug)
        }
        return slugs.map { slug in
            let descriptor = GatewayGroupCatalog.descriptor(forSlugOrLabel: slug)
            let avail = state.availableGroups.first(where: { $0.slug == slug })
            let meta = state.managedGroupKeys[slug]
            var row: [String: Any] = [
                "slug": slug,
                "label": avail?.label ?? descriptor.displayName,
                "authorized": avail != nil,
                "key_configured": meta != nil,
                "masked_key": meta?.maskedKey ?? "未配置",
                "models": state.effectiveModels(forGroupSlug: slug)
            ]
            if let gid = avail?.id { row["group_id"] = gid }
            if let mult = avail?.rateMultiplier { row["rate_multiplier"] = mult }
            if let keyName = meta?.name { row["key_name"] = keyName }
            if let status = meta?.status { row["key_status"] = status }
            return row
        }
    }

    private static func pendingChangesJSON(from diffs: [GatewayModelWhitelistDiff]) -> [[String: Any]] {
        let formatter = ISO8601DateFormatter()
        return diffs.map { diff in
            [
                "group": diff.groupSlug,
                "display_name": diff.groupDisplayName,
                "added_models": diff.addedModels,
                "removed_models": diff.removedModels,
                "previous_models": diff.previousModels,
                "current_models": diff.currentModels,
                "affected_targets": diff.affectedTargets.map(\.rawValue),
                "detected_at": formatter.string(from: diff.detectedAt)
            ]
        }
    }

    private static func renderOutput(
        _ payload: [String: Any],
        jsonOutput: Bool,
        humanSummary: String
    ) throws -> Data {
        if jsonOutput {
            return try JSONSerialization.data(
                withJSONObject: payload,
                options: [.sortedKeys, .withoutEscapingSlashes]
            )
        }
        return Data(GatewayRedaction.scrubText(humanSummary).utf8)
    }
}

private final class ResultBox<T>: @unchecked Sendable {
    private let lock = NSLock()
    private var result: Result<T, Error>?

    func set(_ value: Result<T, Error>) {
        lock.lock()
        result = value
        lock.unlock()
    }

    func get() throws -> T {
        lock.lock()
        defer { lock.unlock() }
        guard let result else {
            throw CoreError.processFailed("命令异步执行未返回结果")
        }
        return try result.get()
    }
}
