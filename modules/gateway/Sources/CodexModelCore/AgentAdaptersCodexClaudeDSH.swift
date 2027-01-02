import Foundation
import TOMLKit

// MARK: - 1. CodexAdapter (~/.codex/config.toml)

public struct CodexAdapter: AgentTargetAdapter {
    public let targetID: AgentTargetID = .codex
    public let displayName: String = AgentTargetID.codex.displayName
    public let environmentPaths: AgentEnvironmentPaths

    public init(environmentPaths: AgentEnvironmentPaths) { self.environmentPaths = environmentPaths }
    private var configTOMLURL: URL { environmentPaths.codexHome.appendingPathComponent("config.toml") }

    public func detectInstalled() -> AgentInstallationStatus {
        let fm = FileManager.default
        let homeExists = fm.fileExists(atPath: environmentPaths.codexHome.path)
        let binary = environmentPaths.codexRuntime ?? environmentPaths.findExecutable(named: "codex")
        let installed = homeExists || binary != nil
        let detected = [environmentPaths.codexHome, configTOMLURL].filter { fm.fileExists(atPath: $0.path) }.map(\.path)
        let mode = currentRoutingMode()
        return AgentInstallationStatus(targetID: targetID, installed: installed, routingMode: mode, detectedPaths: detected, executablePath: binary?.path, summary: installed ? mode.displayTitle : "未检测到 ~/.codex 目录或 codex 可执行文件")
    }

    public func planDiff(context: AgentDistributionContext) throws -> AgentPlanDiff {
        let enabled = context.gatewayState.isAgentEnabled(targetID)
        let apiKey = resolvedKeyForApply(context: context)
        let models = context.gatewayState.effectiveModels(forGroupSlug: "codex")
        guard !enabled || apiKey != nil else {
            return AgentAdapterSupport.missingKeyDiff(adapter: self, installed: detectInstalled().installed, enabled: enabled, groupSlug: "codex", models: models, note: "缺少 Codex 分组 API Key，请先在 OPL Gateway 页面登录并认领/新建密钥。")
        }
        var notes = ["保留官方 ChatGPT 登录态（auth.json / Keychain 不受影响）；custom-models.json 与 models.json 继续由「Codex 模型目录」独立维护"]
        if !enabled { notes.append("暂停网关路由，顶层 model_provider 切回官方默认") }
        return AgentAdapterSupport.planDiff(adapter: self, context: context, installed: detectInstalled().installed, enabled: enabled, groupSlug: "codex", maskedKey: GatewayRedaction.maskSecret(apiKey), models: models, writes: try buildPlannedWrites(context: context, enabled: enabled, apiKey: apiKey), notes: notes)
    }

    public func applyAtomicallyWithBackup(context: AgentDistributionContext) throws -> AgentApplyResult {
        let enabled = context.gatewayState.isAgentEnabled(targetID)
        let apiKey = resolvedKeyForApply(context: context)
        if enabled && apiKey == nil {
            return AgentApplyResult(targetID: targetID, status: "skipped_missing_key", message: "缺少 Codex 分组 API Key，无法写入 [model_providers.gflab]")
        }
        return try AgentAdapterSupport.apply(
            targetID: targetID, context: context, writes: try buildPlannedWrites(context: context, enabled: enabled, apiKey: apiKey),
            noChangeMessage: "Codex config.toml 已是最新状态",
            appliedMessage: enabled ? "已更新 ~/.codex/config.toml 中的 [model_providers.gflab]（保留官方登录态，custom-models.json 与 models.json 继续由 Codex 模型目录维护）" : "已暂停 Codex 网关路由并切回官方订阅模式"
        )
    }

    public func rollbackLastBackup() throws -> AgentRollbackResult { try AgentAdapterSupport.rollbackLatest(targetID: targetID, environmentPaths: environmentPaths) }

    public func verifyConnectivity(context: AgentDistributionContext, transport: GatewayHTTPTransport) async -> AgentConnectivityReport {
        await AgentAdapterSupport.verifyGroupConnectivity(
            targetID: targetID, groupSlug: "codex", endpointPath: "/v1/models", apiKey: resolveEffectiveCodexKey(context: context),
            missingKeyMessage: "未找到可用的 Codex 分组密钥", context: context, transport: transport,
            successMessage: { models, elapsed in "连通正常（\(models.count) 个可用模型，耗时 \(elapsed) ms）" }
        )
    }

    private func currentRoutingMode() -> AgentRoutingMode {
        let authExists = FileManager.default.fileExists(atPath: environmentPaths.codexHome.appendingPathComponent("auth.json").path)
        guard let content = try? String(contentsOf: configTOMLURL, encoding: .utf8), let root = try? TOMLTable(string: content) else {
            return authExists ? .officialSubscription : .unconfigured
        }
        let gflab = root["model_providers"]?.tomlValue.table?["gflab"]?.tomlValue.table
        if root["model_provider"]?.tomlValue.string == "gflab", gflab?["base_url"]?.tomlValue.string != nil { return .gatewayActive }
        return (root["model_provider"] != nil || authExists || gflab != nil) ? .officialSubscription : .unconfigured
    }

    private func existingSameOriginCodexKey(inferenceOrigin: String) -> String? {
        guard let content = try? String(contentsOf: configTOMLURL, encoding: .utf8),
              let gflab = (try? TOMLTable(string: content))?["model_providers"]?.tomlValue.table?["gflab"]?.tomlValue.table,
              let baseURL = gflab["base_url"]?.tomlValue.string,
              let token = gflab["experimental_bearer_token"]?.tomlValue.string else { return nil }
        let normBase = baseURL.trimmingCharacters(in: .whitespacesAndNewlines).trimmingCharacters(in: CharacterSet(charactersIn: "/")).lowercased()
        let expectedV1 = "\(inferenceOrigin.trimmingCharacters(in: .whitespacesAndNewlines).trimmingCharacters(in: CharacterSet(charactersIn: "/")))/v1".lowercased()
        let trimmed = token.trimmingCharacters(in: .whitespacesAndNewlines)
        return (normBase == expectedV1 && !trimmed.isEmpty) ? trimmed : nil
    }

    private func resolvedKeyForApply(context: AgentDistributionContext) -> String? {
        (context.preserveExistingTargetKeys ? existingSameOriginCodexKey(inferenceOrigin: context.gatewayState.inferenceOrigin) : nil) ?? context.key(forGroupSlug: "codex")
    }

    private func resolveEffectiveCodexKey(context: AgentDistributionContext) -> String? {
        if let v = context.key(forGroupSlug: "codex") { return v }
        guard let content = try? String(contentsOf: configTOMLURL, encoding: .utf8),
              let token = (try? TOMLTable(string: content))?["model_providers"]?.tomlValue.table?["gflab"]?.tomlValue.table?["experimental_bearer_token"]?.tomlValue.string,
              !token.isEmpty else { return nil }
        return token
    }

    private func buildPlannedWrites(context: AgentDistributionContext, enabled: Bool, apiKey: String?) throws -> [PlannedFileWrite] {
        let v1 = "\(context.gatewayState.inferenceOrigin)/v1"
        let orig = FileManager.default.fileExists(atPath: configTOMLURL.path) ? try String(contentsOf: configTOMLURL, encoding: .utf8) : ""
        let updated = try Self.updateCodexConfigTOML(original: orig, enabled: enabled, baseURL: v1, apiKey: apiKey, mergedCatalogPath: environmentPaths.codexMergedCatalog.path)
        return [PlannedFileWrite(targetURL: configTOMLURL, data: Data(updated.utf8), permissions: 0o600, summary: enabled ? "设置 model_provider = \"gflab\"，维护 [model_providers.gflab] (base_url=\(v1), key=\(GatewayRedaction.maskSecret(apiKey)))" : "暂停顶层 model_provider = \"gflab\"，切回官方订阅路由")]
    }

    static func updateCodexConfigTOML(original: String, enabled: Bool, baseURL: String, apiKey: String?, mergedCatalogPath: String) throws -> String {
        let parsed: TOMLTable
        do { parsed = try TOMLTable(string: original) }
        catch { throw CoreError.invalidConfiguration("无法解析现有 ~/.codex/config.toml：\(error.localizedDescription)") }

        let existing = parsed["model_providers"]?.tomlValue.table?["gflab"]?.tomlValue.table
        let name = existing?["name"]?.tomlValue.string ?? "OPL Gateway"
        let wireAPI = existing?["wire_api"]?.tomlValue.string ?? "responses"
        let key = apiKey ?? existing?["experimental_bearer_token"]?.tomlValue.string

        let lines = original.isEmpty ? [] : original.components(separatedBy: "\n")
        let tableRe = try NSRegularExpression(pattern: #"^\s*\["#)
        let providerRe = try NSRegularExpression(pattern: #"^\s*model_provider\s*="#)
        let catalogRe = try NSRegularExpression(pattern: #"^\s*model_catalog_json\s*="#)
        let gflabRe = try NSRegularExpression(pattern: #"^\s*\[\s*model_providers\s*\.\s*(?:"gflab"|'gflab'|gflab)\s*\]\s*(?:#.*)?$"#)
        let assignRe = try NSRegularExpression(pattern: #"^\s*(name|base_url|wire_api|experimental_bearer_token)\s*="#)
        let matches = { (re: NSRegularExpression, line: String) in re.firstMatch(in: line, range: NSRange(line.startIndex..<line.endIndex, in: line)) != nil }

        let firstTable = lines.firstIndex { matches(tableRe, $0) } ?? lines.count
        var topLevel: [String] = []
        var foundProvider = false, foundCatalog = false
        for line in lines[..<firstTable] {
            if matches(catalogRe, line) { foundCatalog = true; topLevel.append(line); continue }
            if matches(providerRe, line) {
                foundProvider = true
                if enabled { topLevel.append("model_provider = \"gflab\"") }
                else if parsed["model_provider"]?.tomlValue.string != "gflab" { topLevel.append(line) }
                continue
            }
            topLevel.append(line)
        }
        let insertTop = { (entry: String) in
            topLevel.insert(entry, at: topLevel.lastIndex(where: { !$0.trimmingCharacters(in: .whitespaces).isEmpty }).map { $0 + 1 } ?? topLevel.count)
        }
        if enabled && !foundProvider { insertTop("model_provider = \"gflab\"") }
        if !foundCatalog && parsed["model_catalog_json"] == nil && !mergedCatalogPath.isEmpty { insertTop("model_catalog_json = \"\(tomlEscape(mergedCatalogPath))\"") }

        let canonicalFields = { () -> [String] in
            var f = ["name = \"\(tomlEscape(name))\"", "base_url = \"\(tomlEscape(baseURL))\"", "wire_api = \"\(tomlEscape(wireAPI))\""]
            if let key, !key.isEmpty { f.append("experimental_bearer_token = \"\(tomlEscape(key))\"") }
            return f
        }

        let rest = Array(lines[firstTable...])
        var updatedTables: [String] = [], idx = 0, foundGflab = false
        while idx < rest.count {
            let line = rest[idx]
            if matches(gflabRe, line) {
                foundGflab = true
                updatedTables.append(line)
                idx += 1
                var body: [String] = []
                while idx < rest.count && !matches(tableRe, rest[idx]) {
                    if !matches(assignRe, rest[idx]) { body.append(rest[idx]) }
                    idx += 1
                }
                while body.last?.trimmingCharacters(in: .whitespaces).isEmpty == true { body.removeLast() }
                updatedTables += canonicalFields() + body + [""]
                continue
            }
            updatedTables.append(line)
            idx += 1
        }
        if !foundGflab && (enabled || existing != nil) {
            if updatedTables.isEmpty {
                if topLevel.last?.trimmingCharacters(in: .whitespaces).isEmpty == false { topLevel.append("") }
            } else if updatedTables.last?.trimmingCharacters(in: .whitespaces).isEmpty == false { updatedTables.append("") }
            updatedTables += ["[model_providers.gflab]"] + canonicalFields() + ["requires_openai_auth = true"]
        }

        var rendered = (topLevel + updatedTables).joined(separator: "\n")
        if !rendered.hasSuffix("\n") { rendered += "\n" }
        let verified = try TOMLTable(string: rendered)
        if enabled {
            guard verified["model_provider"]?.tomlValue.string == "gflab",
                  verified["model_providers"]?.tomlValue.table?["gflab"]?.tomlValue.table?["base_url"]?.tomlValue.string == baseURL else {
                throw CoreError.invalidConfiguration("TOML 校验未通过：无法写入 [model_providers.gflab]")
            }
        }
        return rendered
    }

    private static func tomlEscape(_ value: String) -> String { value.replacingOccurrences(of: "\\", with: "\\\\").replacingOccurrences(of: "\"", with: "\\\"") }

    fileprivate static func humanizeModelID(_ id: String) -> String {
        id.split(separator: "-").map { p in
            let l = p.lowercased()
            return l == "gpt" ? "GPT" : l == "opl" ? "OPL" : p.prefix(1).uppercased() + p.dropFirst()
        }.joined(separator: " ")
    }

    static func elapsedMs(since start: ContinuousClock.Instant) -> Int { max(1, AgentAdapterSupport.elapsedMs(since: start)) }
}

// MARK: - 2. ClaudeCodeAdapter (~/.claude/settings.json)

public struct ClaudeCodeAdapter: AgentTargetAdapter {
    public let targetID: AgentTargetID = .claudeCode
    public let displayName: String = AgentTargetID.claudeCode.displayName
    public let environmentPaths: AgentEnvironmentPaths

    public init(environmentPaths: AgentEnvironmentPaths) { self.environmentPaths = environmentPaths }
    private var settingsURL: URL { environmentPaths.claudeHome.appendingPathComponent("settings.json") }

    public func detectInstalled() -> AgentInstallationStatus {
        let fm = FileManager.default
        let binary = environmentPaths.findExecutable(named: "claude")
        let installed = fm.fileExists(atPath: environmentPaths.claudeHome.path) || binary != nil
        let detected = [environmentPaths.claudeHome, settingsURL].filter { fm.fileExists(atPath: $0.path) }.map(\.path)
        let mode = currentRoutingMode()
        return AgentInstallationStatus(targetID: targetID, installed: installed, routingMode: mode, detectedPaths: detected, executablePath: binary?.path, summary: installed ? mode.displayTitle : "未检测到 ~/.claude 目录或 claude CLI")
    }

    public func planDiff(context: AgentDistributionContext) throws -> AgentPlanDiff {
        let enabled = context.gatewayState.isAgentEnabled(targetID)
        let apiKey = resolvedKeyForApply(context: context)
        let models = context.gatewayState.effectiveModels(forGroupSlug: "claude")
        guard !enabled || apiKey != nil else {
            return AgentAdapterSupport.missingKeyDiff(adapter: self, installed: detectInstalled().installed, enabled: enabled, groupSlug: "claude", models: models, note: "缺少 Claude 分组 API Key，请先在 OPL Gateway 页面认领或创建密钥。")
        }
        return AgentAdapterSupport.planDiff(
            adapter: self, context: context, installed: detectInstalled().installed, enabled: enabled, groupSlug: "claude",
            maskedKey: GatewayRedaction.maskSecret(apiKey), models: models, writes: [try buildPlannedWrite(context: context, enabled: enabled, apiKey: apiKey)],
            notes: ["幂等维护 settings.json 中 env.ANTHROPIC_BASE_URL 与 env.ANTHROPIC_AUTH_TOKEN", "完整保留 permissions、hooks、mcpServers 等全部未知配置与官方订阅凭据"]
        )
    }

    public func applyAtomicallyWithBackup(context: AgentDistributionContext) throws -> AgentApplyResult {
        let enabled = context.gatewayState.isAgentEnabled(targetID)
        let apiKey = resolvedKeyForApply(context: context)
        if enabled && apiKey == nil {
            return AgentApplyResult(targetID: targetID, status: "skipped_missing_key", message: "缺少 Claude 分组 API Key，无法写入 ~/.claude/settings.json")
        }
        return try AgentAdapterSupport.apply(
            targetID: targetID, context: context, writes: [try buildPlannedWrite(context: context, enabled: enabled, apiKey: apiKey)],
            noChangeMessage: "Claude Code 配置已是最新状态",
            appliedMessage: enabled ? "已为 Claude Code 启用 OPL Gateway 模式（保留其余全部未知字段）" : "已将 Claude Code 切回官方订阅模式"
        )
    }

    public func rollbackLastBackup() throws -> AgentRollbackResult { try AgentAdapterSupport.rollbackLatest(targetID: targetID, environmentPaths: environmentPaths) }

    public func verifyConnectivity(context: AgentDistributionContext, transport: GatewayHTTPTransport) async -> AgentConnectivityReport {
        await AgentAdapterSupport.verifyGroupConnectivity(
            targetID: targetID, groupSlug: "claude", endpointPath: "/v1/models", apiKey: resolveEffectiveClaudeKey(context: context),
            missingKeyMessage: "未找到可用的 Claude 分组密钥", context: context, transport: transport,
            successMessage: { models, elapsed in "连通正常（\(models.count) 个可用模型，耗时 \(elapsed) ms）" }
        )
    }

    private func loadEnv() -> [String: Any]? {
        guard let data = try? Data(contentsOf: settingsURL), let root = try? JSONSerialization.jsonObject(with: data) as? [String: Any] else { return nil }
        return root["env"] as? [String: Any]
    }

    private func currentRoutingMode() -> AgentRoutingMode {
        guard let env = loadEnv() else { return FileManager.default.fileExists(atPath: environmentPaths.claudeHome.path) ? .officialSubscription : .unconfigured }
        return (!(env["ANTHROPIC_BASE_URL"] as? String ?? "").isEmpty && !(env["ANTHROPIC_AUTH_TOKEN"] as? String ?? "").isEmpty) ? .gatewayActive : .officialSubscription
    }

    private func resolvedKeyForApply(context: AgentDistributionContext) -> String? {
        if context.preserveExistingTargetKeys, let env = loadEnv(),
           let base = env["ANTHROPIC_BASE_URL"] as? String, let token = env["ANTHROPIC_AUTH_TOKEN"] as? String {
            let normBase = base.trimmingCharacters(in: .whitespacesAndNewlines).trimmingCharacters(in: CharacterSet(charactersIn: "/")).lowercased()
            let normOrigin = context.gatewayState.inferenceOrigin.trimmingCharacters(in: .whitespacesAndNewlines).trimmingCharacters(in: CharacterSet(charactersIn: "/")).lowercased()
            let trimmed = token.trimmingCharacters(in: .whitespacesAndNewlines)
            if normBase == normOrigin && !trimmed.isEmpty { return trimmed }
        }
        return context.key(forGroupSlug: "claude")
    }

    private func resolveEffectiveClaudeKey(context: AgentDistributionContext) -> String? {
        context.key(forGroupSlug: "claude") ?? (loadEnv()?["ANTHROPIC_AUTH_TOKEN"] as? String).flatMap { $0.isEmpty ? nil : $0 }
    }

    private func buildPlannedWrite(context: AgentDistributionContext, enabled: Bool, apiKey: String?) throws -> PlannedFileWrite {
        var root: [String: Any] = [:]
        if FileManager.default.fileExists(atPath: settingsURL.path) {
            let raw = try Data(contentsOf: settingsURL)
            if !raw.isEmpty {
                guard let parsed = try JSONSerialization.jsonObject(with: raw) as? [String: Any] else {
                    throw CoreError.invalidConfiguration("~/.claude/settings.json 顶层必须是 JSON 对象")
                }
                root = parsed
            }
        }
        var envDict: [String: Any] = [:]
        if let existing = root["env"] {
            guard let cast = existing as? [String: Any] else { throw CoreError.invalidConfiguration("~/.claude/settings.json 中的 env 字段必须是对象") }
            envDict = cast
        }
        let origin = context.gatewayState.inferenceOrigin
        if enabled, let apiKey {
            envDict["ANTHROPIC_BASE_URL"] = origin; envDict["ANTHROPIC_AUTH_TOKEN"] = apiKey; root["env"] = envDict
        } else {
            envDict.removeValue(forKey: "ANTHROPIC_BASE_URL"); envDict.removeValue(forKey: "ANTHROPIC_AUTH_TOKEN")
            if envDict.isEmpty { root.removeValue(forKey: "env") } else { root["env"] = envDict }
        }
        let rendered = try JSONSerialization.data(withJSONObject: root, options: [.prettyPrinted, .sortedKeys, .withoutEscapingSlashes]) + Data([0x0A])
        return PlannedFileWrite(targetURL: settingsURL, data: rendered, permissions: 0o600, summary: enabled ? "写入 env.ANTHROPIC_BASE_URL=\(origin) 与 env.ANTHROPIC_AUTH_TOKEN=\(GatewayRedaction.maskSecret(apiKey))" : "移除网关环境变量，恢复 Claude 官方订阅登录态")
    }
}

// MARK: - 3. DeepSeekHarnessAdapter (~/.dsh/.credentials.yaml + profiles/*/cordis.patch.yml)

public struct DeepSeekHarnessAdapter: AgentTargetAdapter {
    public static let standardProfiles = ["desktop", "web", "headless", "acp"]
    public let targetID: AgentTargetID = .deepSeekHarness
    public let displayName: String = AgentTargetID.deepSeekHarness.displayName
    public let environmentPaths: AgentEnvironmentPaths

    public init(environmentPaths: AgentEnvironmentPaths) { self.environmentPaths = environmentPaths }
    private var credentialsURL: URL { environmentPaths.dshHome.appendingPathComponent(".credentials.yaml") }
    private var profilesRootURL: URL { environmentPaths.dshHome.appendingPathComponent("profiles", isDirectory: true) }

    public func detectInstalled() -> AgentInstallationStatus {
        let fm = FileManager.default
        let binary = environmentPaths.findExecutable(named: "dsh")
        let installed = fm.fileExists(atPath: environmentPaths.dshHome.path) || binary != nil
        var detected = [environmentPaths.dshHome, credentialsURL].filter { fm.fileExists(atPath: $0.path) }.map(\.path)
        detected += Self.standardProfiles.map { profilesRootURL.appendingPathComponent("\($0)/cordis.patch.yml") }.filter { fm.fileExists(atPath: $0.path) }.map(\.path)
        let mode = currentRoutingMode()
        return AgentInstallationStatus(targetID: targetID, installed: installed, routingMode: mode, detectedPaths: detected, executablePath: binary?.path, summary: installed ? mode.displayTitle : "未检测到 ~/.dsh 目录或 dsh CLI")
    }

    public func planDiff(context: AgentDistributionContext) throws -> AgentPlanDiff {
        let enabled = context.gatewayState.isAgentEnabled(targetID)
        let apiKey = resolvedKeyForApply(context: context)
        let models = resolvedDeepSeekModels(from: context)
        guard !enabled || apiKey != nil else {
            return AgentAdapterSupport.missingKeyDiff(adapter: self, installed: detectInstalled().installed, enabled: enabled, groupSlug: "deepseek", models: models, note: "缺少 DeepSeek 分组 API Key，请先在 OPL Gateway 页面认领或创建密钥。")
        }
        return AgentAdapterSupport.planDiff(
            adapter: self, context: context, installed: detectInstalled().installed, enabled: enabled, groupSlug: "deepseek",
            maskedKey: GatewayRedaction.maskSecret(apiKey), models: models, writes: try buildPlannedWrites(context: context, enabled: enabled, apiKey: apiKey, models: models),
            notes: ["无损维护 ~/.dsh/.credentials.yaml (0600, version: 1, refs.DEEPSEEK_API_KEY) 并保留 records 官方登录授权", "幂等维护各已存在或标准 profile 的 cordis.patch.yml (@deepseek-ai/dsh-llm-deepseek-api-key, systemPromptUpdate: in-history)"]
        )
    }

    public func applyAtomicallyWithBackup(context: AgentDistributionContext) throws -> AgentApplyResult {
        let enabled = context.gatewayState.isAgentEnabled(targetID)
        let apiKey = resolvedKeyForApply(context: context)
        if enabled && apiKey == nil {
            return AgentApplyResult(targetID: targetID, status: "skipped_missing_key", message: "缺少 DeepSeek 分组 API Key，无法写入 ~/.dsh 配置")
        }
        let writes = try buildPlannedWrites(context: context, enabled: enabled, apiKey: apiKey, models: resolvedDeepSeekModels(from: context))
        return try AgentAdapterSupport.apply(
            targetID: targetID, context: context, writes: writes,
            noChangeMessage: "DeepSeek Harness 配置已是最新状态",
            appliedMessage: enabled ? "已同步 DeepSeek Harness 凭据与 \(writes.count - 1) 个 profile 网关补丁" : "已暂停 DeepSeek Harness 网关补丁并切回官方账户模式"
        )
    }

    public func rollbackLastBackup() throws -> AgentRollbackResult { try AgentAdapterSupport.rollbackLatest(targetID: targetID, environmentPaths: environmentPaths) }

    public func verifyConnectivity(context: AgentDistributionContext, transport: GatewayHTTPTransport) async -> AgentConnectivityReport {
        await AgentAdapterSupport.verifyGroupConnectivity(
            targetID: targetID, groupSlug: "deepseek", endpointPath: "/v1/models", apiKey: context.key(forGroupSlug: "deepseek") ?? existingCredentialsDeepSeekKey(),
            missingKeyMessage: "未找到可用的 DeepSeek 分组密钥", context: context, transport: transport,
            successMessage: { models, elapsed in "连通正常（\(models.count) 个可用模型，耗时 \(elapsed) ms）" }
        )
    }

    private func resolvedDeepSeekModels(from context: AgentDistributionContext) -> [String] {
        let models = context.gatewayState.effectiveModels(forGroupSlug: "deepseek")
        return models.isEmpty ? ["deepseek-flash"] : models
    }

    private func targetProfileDirectories() -> [URL] {
        let all = Self.standardProfiles.map { profilesRootURL.appendingPathComponent($0, isDirectory: true) }
        let existing = all.filter { FileManager.default.fileExists(atPath: $0.path) }
        return existing.isEmpty ? all : existing
    }

    private func currentRoutingMode() -> AgentRoutingMode {
        guard let credText = try? String(contentsOf: credentialsURL, encoding: .utf8) else {
            return FileManager.default.fileExists(atPath: environmentPaths.dshHome.path) ? .officialSubscription : .unconfigured
        }
        let active = credText.contains("DEEPSEEK_API_KEY:") && Self.standardProfiles.contains {
            guard let t = try? String(contentsOf: profilesRootURL.appendingPathComponent("\($0)/cordis.patch.yml"), encoding: .utf8) else { return false }
            return t.contains("@deepseek-ai/dsh-llm-deepseek-api-key") && t.contains("baseURL:")
        }
        return active ? .gatewayActive : .officialSubscription
    }

    private func existingCredentialsDeepSeekKey() -> String? {
        guard let text = try? String(contentsOf: credentialsURL, encoding: .utf8) else { return nil }
        for line in text.components(separatedBy: "\n") {
            let trimmed = line.trimmingCharacters(in: .whitespaces)
            guard trimmed.hasPrefix("DEEPSEEK_API_KEY:") else { continue }
            var val = String(trimmed.dropFirst("DEEPSEEK_API_KEY:".count)).trimmingCharacters(in: .whitespaces)
            if (val.hasPrefix("\"") && val.hasSuffix("\"")) || (val.hasPrefix("'") && val.hasSuffix("'")) { val = String(val.dropFirst().dropLast()) }
            if !val.isEmpty { return val }
        }
        return nil
    }

    private func resolvedKeyForApply(context: AgentDistributionContext) -> String? {
        (context.preserveExistingTargetKeys && currentRoutingMode() == .gatewayActive ? existingCredentialsDeepSeekKey() : nil) ?? context.key(forGroupSlug: "deepseek")
    }

    private func buildPlannedWrites(context: AgentDistributionContext, enabled: Bool, apiKey: String?, models: [String]) throws -> [PlannedFileWrite] {
        let fm = FileManager.default
        let origCreds = fm.fileExists(atPath: credentialsURL.path) ? try String(contentsOf: credentialsURL, encoding: .utf8) : ""
        let updatedCreds = try Self.updateCredentialsYAML(original: origCreds, apiKey: enabled ? apiKey : nil)
        var writes = [PlannedFileWrite(targetURL: credentialsURL, data: Data(updatedCreds.utf8), permissions: 0o600, summary: enabled ? "写入 refs.DEEPSEEK_API_KEY = \(GatewayRedaction.maskSecret(apiKey))（0600 权限，保留其他凭据）" : "从 refs 中移除受管 DEEPSEEK_API_KEY（保留官方账号授权记录）")]
        let baseURL = "\(context.gatewayState.inferenceOrigin)/v1"
        for dir in targetProfileDirectories() {
            let patchURL = dir.appendingPathComponent("cordis.patch.yml")
            let origPatch = fm.fileExists(atPath: patchURL.path) ? try String(contentsOf: patchURL, encoding: .utf8) : ""
            let updatedPatch = Self.updateCordisPatchYAML(original: origPatch, enabled: enabled, baseURL: baseURL, models: models, profileName: dir.lastPathComponent)
            writes.append(PlannedFileWrite(targetURL: patchURL, data: Data(updatedPatch.utf8), permissions: 0o600, summary: enabled ? "配置 profile[\(dir.lastPathComponent)] @deepseek-ai/dsh-llm-deepseek-api-key (\(models.joined(separator: ", ")))" : "移除 profile[\(dir.lastPathComponent)] 网关覆盖，恢复默认官方路由"))
        }
        return writes
    }

    static func updateCredentialsYAML(original: String, apiKey: String?) throws -> String {
        if original.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty {
            return (apiKey?.isEmpty == false) ? "version: 1\nrefs:\n  DEEPSEEK_API_KEY: \(yamlScalar(apiKey!))\n" : "version: 1\nrefs: {}\n"
        }
        var lines = original.components(separatedBy: "\n")
        if lines.last == "" { lines.removeLast() }
        let hasVersion = lines.contains { $0.range(of: #"^version\s*:"#, options: .regularExpression) != nil }
        let hasRefs = lines.contains { $0.range(of: #"^refs\s*:"#, options: .regularExpression) != nil }
        if !hasVersion && !hasRefs { lines = ["version: 1", "refs:"] + lines.map { $0.isEmpty ? "" : "  \($0)" } }
        else if !hasVersion { lines.insert("version: 1", at: 0) }

        if let rIdx = lines.firstIndex(where: { $0.range(of: #"^refs\s*:"#, options: .regularExpression) != nil }) {
            let tail = lines[rIdx].replacingOccurrences(of: #"^refs\s*:\s*"#, with: "", options: .regularExpression).trimmingCharacters(in: .whitespaces)
            if ["{}", "null", "~"].contains(tail) {
                if let apiKey, !apiKey.isEmpty { lines[rIdx] = "refs:"; lines.insert("  DEEPSEEK_API_KEY: \(yamlScalar(apiKey))", at: rIdx + 1) }
                return lines.joined(separator: "\n") + "\n"
            }
            var blockEnd = rIdx + 1
            while blockEnd < lines.count {
                let c = lines[blockEnd], t = c.trimmingCharacters(in: .whitespaces)
                if !t.isEmpty && !t.hasPrefix("#") && !c.hasPrefix(" ") && !c.hasPrefix("\t") { break }
                blockEnd += 1
            }
            var replaced = false, newBlock: [String] = []
            for line in lines[(rIdx + 1)..<blockEnd] {
                if line.range(of: #"^\s+DEEPSEEK_API_KEY\s*:"#, options: .regularExpression) != nil {
                    if let apiKey, !apiKey.isEmpty, !replaced { newBlock.append("  DEEPSEEK_API_KEY: \(yamlScalar(apiKey))"); replaced = true }
                    continue
                }
                newBlock.append(line)
            }
            if let apiKey, !apiKey.isEmpty, !replaced {
                newBlock.insert("  DEEPSEEK_API_KEY: \(yamlScalar(apiKey))", at: newBlock.lastIndex(where: { !$0.trimmingCharacters(in: .whitespaces).isEmpty }).map { $0 + 1 } ?? 0)
            }
            let hasEntries = newBlock.contains { let t = $0.trimmingCharacters(in: .whitespaces); return !t.isEmpty && !t.hasPrefix("#") }
            if !hasEntries && apiKey == nil {
                lines[rIdx] = "refs: {}"
                lines.replaceSubrange((rIdx + 1)..<blockEnd, with: newBlock.filter { $0.trimmingCharacters(in: .whitespaces).hasPrefix("#") })
            } else {
                lines.replaceSubrange((rIdx + 1)..<blockEnd, with: newBlock)
            }
        } else if let apiKey, !apiKey.isEmpty {
            lines += ["refs:", "  DEEPSEEK_API_KEY: \(yamlScalar(apiKey))"]
        }
        return lines.joined(separator: "\n") + "\n"
    }

    static func updateCordisPatchYAML(original: String, enabled: Bool, baseURL: String, models: [String], profileName: String = "web") -> String {
        let effectiveModels = models.isEmpty ? ["deepseek-flash"] : models
        let primaryModel = effectiveModels.contains("deepseek-flash") ? "deepseek-flash" : effectiveModels[0]
        let managed: Set<String> = ["llm-deepseek", "agent-default-model"]
        let blocks = splitTopLevelSequenceBlocks(yaml: original)
        let hadDefault = blocks.contains { extractTopLevelItemID(from: $0) == "agent-default-model" }
        var preserved = blocks.compactMap { b -> String? in
            if let id = extractTopLevelItemID(from: b), managed.contains(id) { return nil }
            return b.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty ? nil : b.replacingOccurrences(of: #"\n+$"#, with: "", options: .regularExpression)
        }
        if enabled {
            let modelLines = effectiveModels.flatMap { m -> [String] in
                let display = m == "deepseek-flash" ? "DeepSeek-V4.1-Flash" : CodexAdapter.humanizeModelID(m)
                return ["      - id: \(yamlScalar(m))", "        name: \(yamlScalar(display))", "        contextWindow: 1048576", "        inputModalities:", "          - text", "          - image", "        systemPromptUpdate: in-history"]
            }
            let retry = ["    retryPolicy:", "      mode: normal", "      retryableCodes:", "        - EMPTY_RESPONSE", "        - RATE_LIMIT", "        - SERVER", "        - TIMEOUT", "        - TRANSPORT", "        - MALFORMED_RESPONSE", "        - STREAM_CLOSED"]
            preserved.append((["- id: llm-deepseek", "  name: '@deepseek-ai/dsh-llm-deepseek-api-key'", "  config:", "    apiKeyEnv: DEEPSEEK_API_KEY", "    baseURL: \(yamlScalar(baseURL))", "    reasoningEffort: high", "    models:"] + modelLines + retry).joined(separator: "\n"))
            if profileName != "desktop" || hadDefault {
                preserved.append(["- id: agent-default-model", "  name: '@deepseek-ai/dsh-agent-default-model'", "  config:", "    provider: deepseek-official", "    model: \(yamlScalar(primaryModel))"].joined(separator: "\n"))
            }
        }
        return preserved.isEmpty ? "[]\n" : preserved.joined(separator: "\n\n") + "\n"
    }

    private static func splitTopLevelSequenceBlocks(yaml: String) -> [String] {
        let trimmed = yaml.trimmingCharacters(in: .whitespacesAndNewlines)
        if trimmed.isEmpty || trimmed == "[]" { return [] }
        var blocks: [String] = [], current: [String] = [], seen = false
        for line in yaml.components(separatedBy: "\n") {
            if line.hasPrefix("- ") || line == "-" {
                if seen && !current.isEmpty { blocks.append(current.joined(separator: "\n")); current = [] }
                seen = true
            }
            current.append(line)
        }
        if !current.isEmpty { blocks.append(current.joined(separator: "\n")) }
        return blocks
    }

    private static func extractTopLevelItemID(from block: String) -> String? {
        for line in block.components(separatedBy: "\n") {
            if let match = line.range(of: #"^(?:-\s+id|  id)\s*:\s*([^\s#]+)"#, options: .regularExpression) {
                var val = String(line[match]).components(separatedBy: ":").dropFirst().joined(separator: ":").trimmingCharacters(in: .whitespaces)
                if (val.hasPrefix("'") && val.hasSuffix("'")) || (val.hasPrefix("\"") && val.hasSuffix("\"")) { val = String(val.dropFirst().dropLast()) }
                return val
            }
            let t = line.trimmingCharacters(in: .whitespaces)
            if !line.hasPrefix("-") && !line.hasPrefix(" ") && !t.hasPrefix("#") && !t.isEmpty { break }
        }
        return nil
    }

    private static func yamlScalar(_ raw: String) -> String {
        (raw.range(of: #"^[A-Za-z0-9._/-]+$"#, options: .regularExpression) != nil && !["true", "false", "null", "yes", "no"].contains(raw.lowercased())) ? raw : "'\(raw.replacingOccurrences(of: "'", with: "''"))'"
    }
}
