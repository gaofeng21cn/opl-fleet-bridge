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
        usesCustomSecretStore ? secretStore : FileBackedGatewaySecretStore.defaultStore(forConfigurationURL: gatewayStateURL)
    }
}

public enum GatewayAgentCommand {
    public static let cliSchema = "opl_gateway.cli.v1"

    public static func run(domain: String, arguments: [String], configurationURL: URL, jsonOutput: Bool, dependencies: GatewayCommandDependencies = GatewayCommandDependencies()) throws -> Data {
        let box = ResultBox<Data>()
        let semaphore = DispatchSemaphore(value: 0)
        Task.detached(priority: .userInitiated) {
            do { box.set(.success(try await runAsync(domain: domain, arguments: arguments, configurationURL: configurationURL, jsonOutput: jsonOutput, dependencies: dependencies))) }
            catch { box.set(.failure(error)) }
            semaphore.signal()
        }
        semaphore.wait()
        return try box.get()
    }

    public static func runAsync(domain: String, arguments: [String], configurationURL: URL, jsonOutput: Bool, dependencies: GatewayCommandDependencies = GatewayCommandDependencies()) async throws -> Data {
        var args = arguments
        var gatewayStateURL = GatewayMetadataState.defaultURL(forConfigurationURL: configurationURL)
        if let raw = try consumeFlag("--gateway-state", from: &args) { gatewayStateURL = URL(fileURLWithPath: raw) }
        var explicitHome: URL?
        if let rawHome = try consumeFlag("--home", from: &args)?.trimmingCharacters(in: .whitespacesAndNewlines) {
            guard rawHome.hasPrefix("/") else { throw CatalogCommandError.invalidArguments("--home requires an absolute path") }
            explicitHome = URL(fileURLWithPath: rawHome, isDirectory: true)
        }
        let resolvedHome = explicitHome ?? AgentEnvironmentPaths.resolvedHomeDirectory(environment: dependencies.environment)
        let secretStore = dependencies.resolvedSecretStore(forGatewayStateURL: gatewayStateURL)
        let metadataStore = GatewayMetadataStore(fileURL: gatewayStateURL)
        let coordinator = OPLGatewayCoordinator(secretStore: secretStore, metadataStore: metadataStore, transport: dependencies.transport)
        let envPaths = dependencies.environmentPathsOverride ?? AgentEnvironmentPaths.from(configurationURL: configurationURL, homeDirectory: resolvedHome)
        let orchestrator = AgentDistributionOrchestrator(environmentPaths: envPaths, secretStore: secretStore, metadataStore: metadataStore, transport: dependencies.transport)

        switch domain {
        case "gateway": return try await handleGateway(args: args, coordinator: coordinator, jsonOutput: jsonOutput, dependencies: dependencies)
        case "agents": return try await handleAgents(args: args, orchestrator: orchestrator, metadataStore: metadataStore, jsonOutput: jsonOutput)
        default: throw CatalogCommandError.invalidArguments("Unknown command domain: \(domain)")
        }
    }

    public static func runPassiveBackgroundModelProbeIfConfigured(configurationURL: URL, dependencies: GatewayCommandDependencies = GatewayCommandDependencies()) {
        if dependencies.environment["OPL_GATEWAY_SKIP_BACKGROUND_PROBE"] == "1" { return }
        let stateURL = GatewayMetadataState.defaultURL(forConfigurationURL: configurationURL)
        guard FileManager.default.fileExists(atPath: stateURL.path) else { return }
        let metadataStore = GatewayMetadataStore(fileURL: stateURL)
        guard !metadataStore.load().managedGroupKeys.isEmpty else { return }
        let coordinator = OPLGatewayCoordinator(secretStore: dependencies.secretStore, metadataStore: metadataStore, transport: dependencies.transport)
        let semaphore = DispatchSemaphore(value: 0)
        Task.detached(priority: .utility) { _ = await coordinator.probeAllConfiguredGroups(recordDiffBanner: true); semaphore.signal() }
        _ = semaphore.wait(timeout: .now() + 20)
    }

    private static func consumeFlag(_ name: String, from args: inout [String]) throws -> String? {
        guard let idx = args.firstIndex(of: name) else { return nil }
        guard args.indices.contains(idx + 1) else { throw CatalogCommandError.invalidArguments("\(name) requires a value") }
        let val = args[idx + 1]
        args.removeSubrange(idx...(idx + 1))
        return val
    }

    private static func nextVal(_ flag: String, from remaining: inout [String]) throws -> String {
        guard !remaining.isEmpty else { throw CatalogCommandError.invalidArguments("\(flag) requires a value") }
        return remaining.removeFirst()
    }

    private static func envelope(_ operation: String, status: String = "ok", extra: [String: Any] = [:]) -> [String: Any] {
        var dict: [String: Any] = ["schema": cliSchema, "operation": operation, "status": status]
        for (k, v) in extra { dict[k] = v }
        return dict
    }

    // MARK: - `gateway`

    private static func handleGateway(args: [String], coordinator: OPLGatewayCoordinator, jsonOutput: Bool, dependencies: GatewayCommandDependencies) async throws -> Data {
        var remaining = args
        let subcommand = remaining.isEmpty ? "status" : remaining.removeFirst()
        switch subcommand {
        case "login":
            var email: String?, baseURL: String?, passwordEnvName = "OPL_GATEWAY_PASSWORD", useStdin = false, claimAll = true, probeModels = true
            while !remaining.isEmpty {
                let flag = remaining.removeFirst()
                switch flag {
                case "--email": email = try nextVal(flag, from: &remaining)
                case "--base-url": baseURL = try nextVal(flag, from: &remaining)
                case "--password-env": passwordEnvName = try nextVal(flag, from: &remaining)
                case "--password-stdin": useStdin = true
                case "--no-claim": claimAll = false
                case "--no-probe": probeModels = false
                default: throw CatalogCommandError.invalidArguments("Unknown option for gateway login: \(flag)")
                }
            }
            guard let cleanEmail = (email ?? dependencies.environment["OPL_GATEWAY_EMAIL"])?.trimmingCharacters(in: .whitespacesAndNewlines), !cleanEmail.isEmpty else {
                throw CatalogCommandError.invalidArguments("gateway login requires --email <email> (or OPL_GATEWAY_EMAIL)")
            }
            let resolvedPwd = useStdin ? dependencies.stdinReader() : (dependencies.environment[passwordEnvName].flatMap { $0.isEmpty ? nil : $0 } ?? dependencies.stdinReader())
            guard let password = resolvedPwd, !password.isEmpty else {
                throw CatalogCommandError.invalidArguments("gateway login requires password via \(passwordEnvName) env var or --password-stdin")
            }
            let state = try await coordinator.login(email: cleanEmail, password: password, controlBaseURL: baseURL, claimAllGroups: claimAll, probeModelsAfterLogin: probeModels)
            return try renderOutput(
                envelope("gateway.login", extra: ["signed_in": true, "account": accountJSON(from: state.account), "available_groups_count": state.availableGroups.count, "managed_keys_count": state.managedGroupKeys.count, "groups": groupsArrayJSON(from: state)]),
                jsonOutput: jsonOutput, humanSummary: "已登录 OPL Gateway（\(state.account?.profile.email ?? cleanEmail)），就绪分组密钥：\(state.managedGroupKeys.count) 个。"
            )
        case "logout":
            let state = try await coordinator.logout(clearGroupKeysFromVault: remaining.contains("--clear-keys"))
            return try renderOutput(envelope("gateway.logout", extra: ["signed_in": false, "retained_group_keys": state.managedGroupKeys.count]), jsonOutput: jsonOutput, humanSummary: "已注销 OPL Gateway 登录会话。")
        case "status":
            var state = coordinator.currentState()
            if remaining.contains("--refresh") && coordinator.isSignedIn() { state = (try? await coordinator.refreshAccountAndGroups()) ?? state }
            let signedIn = coordinator.isSignedIn()
            let label = state.account?.profile.email ?? (signedIn ? "已登录" : "未登录")
            return try renderOutput(
                envelope("gateway.status", extra: ["signed_in": signedIn, "control_base_url": state.controlBaseURL, "inference_origin": state.inferenceOrigin, "host_identifier": state.hostIdentifier, "account": accountJSON(from: state.account), "available_groups_count": state.availableGroups.count, "managed_keys_count": state.managedGroupKeys.count, "cached_model_groups_count": state.modelCache.count, "pending_model_changes": pendingChangesJSON(from: state.pendingModelChanges)]),
                jsonOutput: jsonOutput, humanSummary: "OPL Gateway 状态：\(label)｜分组密钥 \(state.managedGroupKeys.count) 个｜待同步模型变更 \(state.pendingModelChanges.count) 项"
            )
        case "groups":
            var claimSlug: String?, claimAll = false, forceCreate = false, refreshFirst = false
            while !remaining.isEmpty {
                let flag = remaining.removeFirst()
                switch flag {
                case "--claim": let v = try nextVal(flag, from: &remaining); if v == "all" { claimAll = true } else { claimSlug = v }
                case "--claim-all": claimAll = true
                case "--create-new": forceCreate = true
                case "--refresh": refreshFirst = true
                default: throw CatalogCommandError.invalidArguments("Unknown option for gateway groups: \(flag)")
                }
            }
            if refreshFirst { _ = try await coordinator.refreshAccountAndGroups() }
            if claimAll { _ = try await coordinator.claimOrCreateAllAuthorizedGroupKeys() }
            else if let claimSlug { _ = try await coordinator.claimOrCreateGroupKey(groupSlug: claimSlug, adoptExistingInGroup: !forceCreate, forceCreateNew: forceCreate) }
            let list = groupsArrayJSON(from: coordinator.currentState())
            let lines = list.map { "- \($0["label"] as? String ?? $0["slug"] as? String ?? "?") (\($0["slug"] as? String ?? "?")): \($0["masked_key"] as? String ?? "未配置")" }
            return try renderOutput(envelope("gateway.groups", extra: ["groups": list]), jsonOutput: jsonOutput, humanSummary: (["OPL Gateway 协议分组（\(list.count)）："] + lines).joined(separator: "\n"))
        case "models":
            var targetGroup: String?, refresh = false
            while !remaining.isEmpty {
                let flag = remaining.removeFirst()
                switch flag {
                case "--group": targetGroup = try nextVal(flag, from: &remaining)
                case "--refresh": refresh = true
                default: throw CatalogCommandError.invalidArguments("Unknown option for gateway models: \(flag)")
                }
            }
            var diffs: [GatewayModelWhitelistDiff] = []
            if refresh {
                if let targetGroup {
                    if let d = (await coordinator.probeGroupModels(groupSlug: targetGroup, recordDiffBanner: true)).diff, d.hasChanges { diffs.append(d) }
                } else {
                    diffs = (await coordinator.probeAllConfiguredGroups(recordDiffBanner: true)).diffs
                }
            }
            let state = coordinator.currentState()
            let known = GatewayGroupCatalog.knownGroups.map(\.slug)
            let slugs = targetGroup.map { [GatewayGroupCatalog.descriptor(forSlugOrLabel: $0).slug] } ?? (known + state.availableGroups.map(\.slug).filter { !known.contains($0) })
            let fmt = ISO8601DateFormatter()
            let catalogJSON: [[String: Any]] = slugs.map { slug in
                let desc = GatewayGroupCatalog.descriptor(forSlugOrLabel: slug), cache = state.modelCache[slug]
                var row: [String: Any] = ["group": slug, "display_name": desc.displayName, "discovery_kind": desc.discoveryKind.rawValue, "models": state.effectiveModels(forGroupSlug: slug), "source": cache != nil ? "probed_cache" : "defaults"]
                if let cache { row["probed_at"] = fmt.string(from: cache.probedAt); row["endpoint"] = cache.endpoint; if let err = cache.lastError { row["last_error"] = err } }
                return row
            }
            let lines = catalogJSON.map { "- \($0["display_name"] as? String ?? ""): \((($0["models"] as? [String]) ?? []).joined(separator: ", ").isEmpty ? "（无）" : (($0["models"] as? [String]) ?? []).joined(separator: ", "))" }
            return try renderOutput(envelope("gateway.models", extra: ["catalogs": catalogJSON, "detected_changes": pendingChangesJSON(from: diffs.isEmpty ? state.pendingModelChanges : diffs)]), jsonOutput: jsonOutput, humanSummary: (["OPL Gateway 分组可用模型："] + lines).joined(separator: "\n"))
        case "help", "--help":
            return try renderOutput(envelope("gateway.help", status: "help", extra: ["subcommands": ["login", "logout", "status", "groups", "models"]]), jsonOutput: jsonOutput, humanSummary: "Usage: CodexModelSync gateway <login|logout|status|groups|models> [--json]")
        default: throw CatalogCommandError.invalidArguments("Unknown gateway subcommand: \(subcommand)")
        }
    }

    // MARK: - `agents`

    private static func handleAgents(args: [String], orchestrator: AgentDistributionOrchestrator, metadataStore: GatewayMetadataStore, jsonOutput: Bool) async throws -> Data {
        var remaining = args
        let subcommand = remaining.isEmpty ? "plan" : remaining.removeFirst()
        if subcommand == "help" || subcommand == "--help" {
            return try renderOutput(envelope("agents.help", status: "help", extra: ["subcommands": ["plan", "apply", "doctor", "rollback"], "targets": AgentTargetID.allCases.map(\.rawValue)]), jsonOutput: jsonOutput, humanSummary: "Usage: CodexModelSync agents <plan|apply|doctor|rollback> [--target <codex|claude|dsh|crommacode|agy> | --all] [--json]")
        }
        var selected: [AgentTargetID] = [], selectAll = false, onlyInstalled = false, syncModelChanges = false, toggle: Bool?
        while !remaining.isEmpty {
            let flag = remaining.removeFirst()
            switch flag {
            case "--target":
                let raw = try nextVal(flag, from: &remaining)
                guard let parsed = AgentTargetID.parse(raw) else {
                    throw CatalogCommandError.invalidArguments("Unknown agent target '\(raw)'; valid targets: \(AgentTargetID.allCases.map(\.rawValue).joined(separator: ", "))")
                }
                if !selected.contains(parsed) { selected.append(parsed) }
            case "--all": selectAll = true
            case "--dry-run": break
            case "--only-installed": onlyInstalled = true
            case "--sync-model-changes": syncModelChanges = true
            case "--enable": toggle = true
            case "--disable": toggle = false
            default: throw CatalogCommandError.invalidArguments("Unknown option for agents \(subcommand): \(flag)")
            }
        }
        if (subcommand == "apply" || subcommand == "rollback") && !selectAll && selected.isEmpty && !syncModelChanges {
            throw CatalogCommandError.invalidArguments("agents \(subcommand) requires --target <id> or --all")
        }
        let targets = (selectAll || selected.isEmpty) ? (selected.isEmpty ? AgentTargetID.allCases : selected) : selected
        if let toggle {
            var state = metadataStore.load()
            for t in targets { state.setAgentEnabled(toggle, for: t) }
            try metadataStore.save(state)
        }
        switch subcommand {
        case "plan":
            let installMap = Dictionary(uniqueKeysWithValues: orchestrator.detectAll().map { ($0.targetID, $0) })
            let plans = orchestrator.plan(targets: targets)
            var entries: [[String: Any]] = [], lines: [String] = []
            for (idx, item) in plans.enumerated() {
                let tid = targets[idx], inst = installMap[tid]
                switch item {
                case .success(let diff):
                    entries.append(["target": diff.targetID.rawValue, "display_name": diff.targetName, "installed": diff.installed, "routing_mode": inst?.routingMode.rawValue ?? "unconfigured", "desired_enabled": diff.desiredEnabled, "required_group": diff.requiredGroupSlug, "masked_key": diff.maskedKeyPreview, "model_whitelist": diff.modelWhitelist, "has_changes": diff.hasChanges, "files": diff.files.map { ["path": $0.path, "action": $0.action, "permissions": $0.permissionsOctal, "summary": $0.summary] }, "notes": diff.notes])
                    lines.append("- \(diff.targetName) [\(diff.installed ? "已安装" : "未安装")]: \(diff.hasChanges ? "待变更" : "无变更") (key: \(diff.maskedKeyPreview))")
                case .failure(let err):
                    let scrubbed = GatewayRedaction.scrubText(err.localizedDescription)
                    entries.append(["target": tid.rawValue, "display_name": tid.displayName, "installed": inst?.installed ?? false, "status": "error", "error": scrubbed])
                    lines.append("- \(tid.displayName): 规划失败（\(scrubbed)）")
                }
            }
            return try renderOutput(envelope("agents.plan", extra: ["targets": entries]), jsonOutput: jsonOutput, humanSummary: (["Agent 配置差异预览："] + lines).joined(separator: "\n"))
        case "apply":
            let results = syncModelChanges ? orchestrator.syncAffectedAgentsForPendingModelChanges() : orchestrator.apply(targets: targets, onlyInstalled: onlyInstalled)
            let rows = results.map { res -> [String: Any] in
                var d: [String: Any] = ["target": res.targetID.rawValue, "display_name": res.targetID.displayName, "status": res.status, "written_files": res.writtenFiles, "message": res.message]
                if let b = res.backupBatchID { d["backup_batch_id"] = b }
                if let p = res.backupDirectoryPath { d["backup_directory"] = p }
                return d
            }
            return try renderOutput(envelope("agents.apply", status: results.contains { $0.status == "failed" } ? "partial_failure" : "ok", extra: ["results": rows]), jsonOutput: jsonOutput, humanSummary: (["Agent 配置应用结果："] + results.map { "- [\($0.targetID.displayName)] \($0.status): \($0.message)" }).joined(separator: "\n"))
        case "doctor":
            let reports = await orchestrator.doctor(targets: targets)
            let rows = reports.map { rep -> [String: Any] in
                var d: [String: Any] = ["target": rep.targetID.rawValue, "display_name": rep.targetID.displayName, "ok": rep.ok, "latency_ms": rep.latencyMs, "endpoint": rep.endpoint, "verified_models": rep.verifiedModels, "message": rep.message]
                if let s = rep.httpStatus { d["http_status"] = s }
                if let a = rep.acpConvergenceVerified { d["acp_convergence_verified"] = a }
                return d
            }
            return try renderOutput(envelope("agents.doctor", status: reports.allSatisfy(\.ok) ? "ok" : "degraded", extra: ["reports": rows]), jsonOutput: jsonOutput, humanSummary: (["Agent 连通性体检："] + reports.map { "- [\($0.targetID.displayName)] \($0.ok ? "PASS" : "FAIL") (\($0.latencyMs) ms): \($0.message)" }).joined(separator: "\n"))
        case "rollback":
            let results = orchestrator.rollback(targets: targets)
            let rows = results.map { res -> [String: Any] in
                var d: [String: Any] = ["target": res.targetID.rawValue, "display_name": res.targetID.displayName, "status": res.status, "restored_files": res.restoredFiles, "removed_created_files": res.removedCreatedFiles, "message": res.message]
                if let b = res.restoredBatchID { d["restored_batch_id"] = b }
                return d
            }
            return try renderOutput(envelope("agents.rollback", status: results.contains { $0.status == "failed" } ? "partial_failure" : "ok", extra: ["results": rows]), jsonOutput: jsonOutput, humanSummary: (["Agent 备份回滚结果："] + results.map { "- [\($0.targetID.displayName)] \($0.status): \($0.message)" }).joined(separator: "\n"))
        default: throw CatalogCommandError.invalidArguments("Unknown agents subcommand: \(subcommand)")
        }
    }

    private static func accountJSON(from summary: GatewayAccountSummary?) -> Any {
        guard let summary else { return NSNull() }
        let p = summary.profile
        var dict: [String: Any] = ["status": p.status, "balance_currency": p.balanceCurrency, "updated_at": ISO8601DateFormatter().string(from: summary.updatedAt)]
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
        let known = GatewayGroupCatalog.knownGroups.map(\.slug)
        return (known + state.availableGroups.map(\.slug).filter { !known.contains($0) }).map { slug in
            let desc = GatewayGroupCatalog.descriptor(forSlugOrLabel: slug)
            let avail = state.availableGroups.first { $0.slug == slug }, meta = state.managedGroupKeys[slug]
            var row: [String: Any] = ["slug": slug, "label": avail?.label ?? desc.displayName, "authorized": avail != nil, "key_configured": meta != nil, "masked_key": meta?.maskedKey ?? "未配置", "models": state.effectiveModels(forGroupSlug: slug)]
            if let gid = avail?.id { row["group_id"] = gid }
            if let mult = avail?.rateMultiplier { row["rate_multiplier"] = mult }
            if let keyName = meta?.name { row["key_name"] = keyName }
            if let status = meta?.status { row["key_status"] = status }
            return row
        }
    }

    private static func pendingChangesJSON(from diffs: [GatewayModelWhitelistDiff]) -> [[String: Any]] {
        let fmt = ISO8601DateFormatter()
        return diffs.map { ["group": $0.groupSlug, "display_name": $0.groupDisplayName, "added_models": $0.addedModels, "removed_models": $0.removedModels, "previous_models": $0.previousModels, "current_models": $0.currentModels, "affected_targets": $0.affectedTargets.map(\.rawValue), "detected_at": fmt.string(from: $0.detectedAt)] }
    }

    private static func renderOutput(_ payload: [String: Any], jsonOutput: Bool, humanSummary: String) throws -> Data {
        if jsonOutput { return try JSONSerialization.data(withJSONObject: payload, options: [.sortedKeys, .withoutEscapingSlashes]) }
        return Data(GatewayRedaction.scrubText(humanSummary).utf8)
    }
}

private final class ResultBox<T: Sendable>: @unchecked Sendable {
    private let lock = NSLock()
    private var result: Result<T, Error>?
    func set(_ value: Result<T, Error>) { lock.lock(); result = value; lock.unlock() }
    func get() throws -> T {
        lock.lock(); defer { lock.unlock() }
        guard let result else { throw CoreError.processFailed("命令异步执行未返回结果") }
        return try result.get()
    }
}
