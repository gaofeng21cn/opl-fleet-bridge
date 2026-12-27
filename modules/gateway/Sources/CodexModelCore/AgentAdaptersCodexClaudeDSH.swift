import Foundation
import TOMLKit

// MARK: - 1. CodexAdapter (~/.codex/config.toml + custom-models.json + models.json)

public struct CodexAdapter: AgentTargetAdapter {
    public let targetID: AgentTargetID = .codex
    public let displayName: String = AgentTargetID.codex.displayName
    public let environmentPaths: AgentEnvironmentPaths

    public init(environmentPaths: AgentEnvironmentPaths) {
        self.environmentPaths = environmentPaths
    }

    private var configTOMLURL: URL {
        environmentPaths.codexHome.appendingPathComponent("config.toml")
    }

    public func detectInstalled() -> AgentInstallationStatus {
        let fm = FileManager.default
        let homeExists = fm.fileExists(atPath: environmentPaths.codexHome.path)
        let binary = environmentPaths.codexRuntime ?? environmentPaths.findExecutable(named: "codex")
        let installed = homeExists || binary != nil

        var detectedPaths: [String] = []
        if homeExists { detectedPaths.append(environmentPaths.codexHome.path) }
        if fm.fileExists(atPath: configTOMLURL.path) { detectedPaths.append(configTOMLURL.path) }

        let mode = currentRoutingMode()
        let summary: String
        if !installed {
            summary = "未检测到 ~/.codex 目录或 codex 可执行文件"
        } else {
            summary = mode.displayTitle
        }

        return AgentInstallationStatus(
            targetID: targetID,
            installed: installed,
            routingMode: mode,
            detectedPaths: detectedPaths,
            executablePath: binary?.path,
            summary: summary
        )
    }

    public func planDiff(context: AgentDistributionContext) throws -> AgentPlanDiff {
        let status = detectInstalled()
        let enabled = context.gatewayState.isAgentEnabled(targetID)
        let apiKey = resolvedKeyForApply(context: context)
        let models = context.gatewayState.effectiveModels(forGroupSlug: "codex")

        guard !enabled || apiKey != nil else {
            return AgentPlanDiff(
                targetID: targetID,
                targetName: displayName,
                installed: status.installed,
                desiredEnabled: enabled,
                requiredGroupSlug: "codex",
                maskedKeyPreview: "未配置",
                modelWhitelist: models,
                hasChanges: false,
                files: [],
                notes: ["缺少 Codex 分组 API Key，请先在 OPL Gateway 页面登录并认领/新建密钥。"]
            )
        }

        let writes = try buildPlannedWrites(context: context, enabled: enabled, apiKey: apiKey)
        let engine = AtomicFileBackupEngine(backupRootDirectory: context.environmentPaths.backupRootDirectory)
        let preview = engine.previewChanges(for: writes)

        var notes = ["保留官方 ChatGPT 登录态（auth.json / Keychain 不受影响）；custom-models.json 与 models.json 继续由「Codex 模型目录」独立维护"]
        if !enabled {
            notes.append("暂停网关路由，顶层 model_provider 切回官方默认")
        }
        return AgentPlanDiff(
            targetID: targetID,
            targetName: displayName,
            installed: status.installed,
            desiredEnabled: enabled,
            requiredGroupSlug: "codex",
            maskedKeyPreview: GatewayRedaction.maskSecret(apiKey),
            modelWhitelist: models,
            hasChanges: preview.hasChanges,
            files: preview.items,
            notes: notes
        )
    }

    public func applyAtomicallyWithBackup(context: AgentDistributionContext) throws -> AgentApplyResult {
        let enabled = context.gatewayState.isAgentEnabled(targetID)
        let apiKey = resolvedKeyForApply(context: context)
        if enabled && apiKey == nil {
            return AgentApplyResult(
                targetID: targetID,
                status: "skipped_missing_key",
                message: "缺少 Codex 分组 API Key，无法写入 [model_providers.gflab]"
            )
        }
        let writes = try buildPlannedWrites(context: context, enabled: enabled, apiKey: apiKey)
        let engine = AtomicFileBackupEngine(backupRootDirectory: context.environmentPaths.backupRootDirectory)
        let outcome = try engine.applyAtomically(
            targetID: targetID,
            writes: writes,
            faultInjector: context.faultInjector
        )

        if outcome.writtenPaths.isEmpty {
            return AgentApplyResult(
                targetID: targetID,
                status: "no_change",
                message: "Codex config.toml 已是最新状态"
            )
        }
        return AgentApplyResult(
            targetID: targetID,
            status: "applied",
            backupBatchID: outcome.batchID,
            backupDirectoryPath: outcome.backupDir?.path,
            writtenFiles: outcome.writtenPaths,
            message: enabled
                ? "已更新 ~/.codex/config.toml 中的 [model_providers.gflab]（保留官方登录态，custom-models.json 与 models.json 继续由 Codex 模型目录维护）"
                : "已暂停 Codex 网关路由并切回官方订阅模式"
        )
    }

    public func rollbackLastBackup() throws -> AgentRollbackResult {
        let engine = AtomicFileBackupEngine(backupRootDirectory: environmentPaths.backupRootDirectory)
        return try engine.rollbackLatest(for: targetID)
    }

    public func verifyConnectivity(
        context: AgentDistributionContext,
        transport: GatewayHTTPTransport
    ) async -> AgentConnectivityReport {
        let start = ContinuousClock.now
        let baseOrigin = context.gatewayState.inferenceOrigin
        let endpoint = "\(baseOrigin)/v1/models"
        guard let key = resolveEffectiveCodexKey(context: context) else {
            return AgentConnectivityReport(
                targetID: targetID,
                ok: false,
                latencyMs: 0,
                endpoint: endpoint,
                message: "未找到可用的 Codex 分组密钥"
            )
        }
        let client = OPLGatewayControlClient(
            controlBaseURL: context.gatewayState.controlBaseURL,
            inferenceOrigin: baseOrigin,
            transport: transport,
            requestTimeout: 10
        )
        do {
            let (models, actualEndpoint) = try await client.discoverModels(forGroupSlug: "codex", apiKey: key)
            let elapsed = Self.elapsedMs(since: start)
            return AgentConnectivityReport(
                targetID: targetID,
                ok: true,
                httpStatus: 200,
                latencyMs: elapsed,
                endpoint: actualEndpoint,
                verifiedModels: models,
                message: "连通正常（\(models.count) 个可用模型，耗时 \(elapsed) ms）"
            )
        } catch let error as OPLGatewayControlError {
            let elapsed = Self.elapsedMs(since: start)
            return AgentConnectivityReport(
                targetID: targetID,
                ok: false,
                httpStatus: error.status,
                latencyMs: elapsed,
                endpoint: endpoint,
                message: error.message
            )
        } catch {
            let elapsed = Self.elapsedMs(since: start)
            return AgentConnectivityReport(
                targetID: targetID,
                ok: false,
                latencyMs: elapsed,
                endpoint: endpoint,
                message: error.localizedDescription
            )
        }
    }

    // MARK: - Helpers

    private func currentRoutingMode() -> AgentRoutingMode {
        guard FileManager.default.fileExists(atPath: configTOMLURL.path),
              let content = try? String(contentsOf: configTOMLURL, encoding: .utf8),
              let root = try? TOMLTable(string: content) else {
            let authFile = environmentPaths.codexHome.appendingPathComponent("auth.json")
            return FileManager.default.fileExists(atPath: authFile.path) ? .officialSubscription : .unconfigured
        }
        let activeProvider = root["model_provider"]?.tomlValue.string
        let gflab = root["model_providers"]?.tomlValue.table?["gflab"]?.tomlValue.table
        if activeProvider == "gflab", gflab?["base_url"]?.tomlValue.string != nil {
            return .gatewayActive
        }
        if activeProvider != nil || FileManager.default.fileExists(atPath: environmentPaths.codexHome.appendingPathComponent("auth.json").path) {
            return .officialSubscription
        }
        return gflab != nil ? .officialSubscription : .unconfigured
    }

    private func existingSameOriginCodexKey(inferenceOrigin: String) -> String? {
        guard FileManager.default.fileExists(atPath: configTOMLURL.path),
              let content = try? String(contentsOf: configTOMLURL, encoding: .utf8),
              let root = try? TOMLTable(string: content),
              let gflab = root["model_providers"]?.tomlValue.table?["gflab"]?.tomlValue.table,
              let baseURL = gflab["base_url"]?.tomlValue.string,
              let token = gflab["experimental_bearer_token"]?.tomlValue.string else {
            return nil
        }
        let normalizedBase = baseURL.trimmingCharacters(in: .whitespacesAndNewlines)
            .trimmingCharacters(in: CharacterSet(charactersIn: "/")).lowercased()
        let expectedV1 = "\(inferenceOrigin.trimmingCharacters(in: .whitespacesAndNewlines).trimmingCharacters(in: CharacterSet(charactersIn: "/")))/v1".lowercased()
        let trimmedToken = token.trimmingCharacters(in: .whitespacesAndNewlines)
        guard normalizedBase == expectedV1, !trimmedToken.isEmpty else {
            return nil
        }
        return trimmedToken
    }

    private func resolvedKeyForApply(context: AgentDistributionContext) -> String? {
        if context.preserveExistingTargetKeys,
           let preserved = existingSameOriginCodexKey(inferenceOrigin: context.gatewayState.inferenceOrigin) {
            return preserved
        }
        return context.key(forGroupSlug: "codex")
    }

    private func resolveEffectiveCodexKey(context: AgentDistributionContext) -> String? {
        if let fromVault = context.key(forGroupSlug: "codex") {
            return fromVault
        }
        if FileManager.default.fileExists(atPath: configTOMLURL.path),
           let content = try? String(contentsOf: configTOMLURL, encoding: .utf8),
           let root = try? TOMLTable(string: content),
           let gflab = root["model_providers"]?.tomlValue.table?["gflab"]?.tomlValue.table,
           let token = gflab["experimental_bearer_token"]?.tomlValue.string,
           !token.isEmpty {
            return token
        }
        return nil
    }

    private func buildPlannedWrites(
        context: AgentDistributionContext,
        enabled: Bool,
        apiKey: String?
    ) throws -> [PlannedFileWrite] {
        let inferenceV1 = "\(context.gatewayState.inferenceOrigin)/v1"
        let originalTOML = FileManager.default.fileExists(atPath: configTOMLURL.path)
            ? try String(contentsOf: configTOMLURL, encoding: .utf8)
            : ""

        let updatedTOML = try Self.updateCodexConfigTOML(
            original: originalTOML,
            enabled: enabled,
            baseURL: inferenceV1,
            apiKey: apiKey,
            mergedCatalogPath: environmentPaths.codexMergedCatalog.path
        )
        let masked = GatewayRedaction.maskSecret(apiKey)
        return [
            PlannedFileWrite(
                targetURL: configTOMLURL,
                data: Data(updatedTOML.utf8),
                permissions: 0o600,
                summary: enabled
                    ? "设置 model_provider = \"gflab\"，维护 [model_providers.gflab] (base_url=\(inferenceV1), key=\(masked))"
                    : "暂停顶层 model_provider = \"gflab\"，切回官方订阅路由"
            )
        ]
    }

    /// Validates existing TOML with `TOMLKit`, preserves all comments/tables (`[profiles.*]`, `[features.*]`, etc.),
    /// and updates `[model_providers.gflab]` + top-level `model_provider` without touching `auth.json`.
    static func updateCodexConfigTOML(
        original: String,
        enabled: Bool,
        baseURL: String,
        apiKey: String?,
        mergedCatalogPath: String
    ) throws -> String {
        // Validate input TOML via TOMLKit so corrupt files are never clobbered.
        let parsedOriginal: TOMLTable
        do {
            parsedOriginal = try TOMLTable(string: original)
        } catch {
            throw CoreError.invalidConfiguration("无法解析现有 ~/.codex/config.toml：\(error.localizedDescription)")
        }

        let existingGflab = parsedOriginal["model_providers"]?.tomlValue.table?["gflab"]?.tomlValue.table
        let preservedName = existingGflab?["name"]?.tomlValue.string ?? "OPL Gateway"
        let preservedWireAPI = existingGflab?["wire_api"]?.tomlValue.string ?? "responses"
        let resolvedKey = apiKey ?? existingGflab?["experimental_bearer_token"]?.tomlValue.string

        var lines = original.isEmpty ? [] : original.components(separatedBy: "\n")

        // Step 1: Update or remove top-level `model_provider` & ensure `model_catalog_json` if absent.
        let tableHeaderRegex = try NSRegularExpression(pattern: #"^\s*\["#)
        let modelProviderRegex = try NSRegularExpression(pattern: #"^\s*model_provider\s*="#)
        let catalogRegex = try NSRegularExpression(pattern: #"^\s*model_catalog_json\s*="#)

        var firstTableIndex = lines.count
        for (idx, line) in lines.enumerated() {
            let nsRange = NSRange(line.startIndex..<line.endIndex, in: line)
            if tableHeaderRegex.firstMatch(in: line, range: nsRange) != nil {
                firstTableIndex = idx
                break
            }
        }

        var topLevel = Array(lines[0..<firstTableIndex])
        let restTables = Array(lines[firstTableIndex..<lines.count])

        var foundModelProvider = false
        var foundCatalog = false
        var newTopLevel: [String] = []

        for line in topLevel {
            let nsRange = NSRange(line.startIndex..<line.endIndex, in: line)
            if catalogRegex.firstMatch(in: line, range: nsRange) != nil {
                foundCatalog = true
                newTopLevel.append(line)
                continue
            }
            if modelProviderRegex.firstMatch(in: line, range: nsRange) != nil {
                foundModelProvider = true
                if enabled {
                    newTopLevel.append("model_provider = \"gflab\"")
                } else {
                    // Only remove if currently set to gflab; preserve any other custom provider!
                    if parsedOriginal["model_provider"]?.tomlValue.string == "gflab" {
                        continue
                    } else {
                        newTopLevel.append(line)
                    }
                }
                continue
            }
            newTopLevel.append(line)
        }

        if enabled && !foundModelProvider {
            let insertionIndex = newTopLevel.lastIndex(where: { !$0.trimmingCharacters(in: .whitespaces).isEmpty })
                .map { $0 + 1 } ?? newTopLevel.count
            newTopLevel.insert("model_provider = \"gflab\"", at: insertionIndex)
        }
        if !foundCatalog && parsedOriginal["model_catalog_json"] == nil && !mergedCatalogPath.isEmpty {
            let escapedCatalog = tomlEscape(mergedCatalogPath)
            let insertionIndex = newTopLevel.lastIndex(where: { !$0.trimmingCharacters(in: .whitespaces).isEmpty })
                .map { $0 + 1 } ?? newTopLevel.count
            newTopLevel.insert("model_catalog_json = \"\(escapedCatalog)\"", at: insertionIndex)
        }
        topLevel = newTopLevel

        // Step 2: Update or append `[model_providers.gflab]` section while preserving unknown keys inside `[model_providers.gflab]`.
        var updatedTables: [String] = []
        let gflabHeaderRegex = try NSRegularExpression(
            pattern: #"^\s*\[\s*model_providers\s*\.\s*(?:"gflab"|'gflab'|gflab)\s*\]\s*(?:#.*)?$"#
        )
        let keyAssignRegex = try NSRegularExpression(
            pattern: #"^\s*(name|base_url|wire_api|experimental_bearer_token)\s*="#
        )

        var idx = 0
        var foundGflabSection = false
        while idx < restTables.count {
            let line = restTables[idx]
            let nsRange = NSRange(line.startIndex..<line.endIndex, in: line)
            if gflabHeaderRegex.firstMatch(in: line, range: nsRange) != nil {
                foundGflabSection = true
                updatedTables.append(line)
                idx += 1
                var sectionBody: [String] = []
                while idx < restTables.count {
                    let bodyLine = restTables[idx]
                    let bodyRange = NSRange(bodyLine.startIndex..<bodyLine.endIndex, in: bodyLine)
                    if tableHeaderRegex.firstMatch(in: bodyLine, range: bodyRange) != nil {
                        break
                    }
                    if keyAssignRegex.firstMatch(in: bodyLine, range: bodyRange) == nil {
                        sectionBody.append(bodyLine)
                    }
                    idx += 1
                }
                // Trim trailing blank lines inside body before re-emitting canonical managed fields + preserved extra lines
                while sectionBody.last?.trimmingCharacters(in: .whitespaces).isEmpty == true {
                    sectionBody.removeLast()
                }
                updatedTables.append("name = \"\(tomlEscape(preservedName))\"")
                updatedTables.append("base_url = \"\(tomlEscape(baseURL))\"")
                updatedTables.append("wire_api = \"\(tomlEscape(preservedWireAPI))\"")
                if let resolvedKey, !resolvedKey.isEmpty {
                    updatedTables.append("experimental_bearer_token = \"\(tomlEscape(resolvedKey))\"")
                }
                updatedTables.append(contentsOf: sectionBody)
                updatedTables.append("")
                continue
            }
            updatedTables.append(line)
            idx += 1
        }

        if !foundGflabSection, enabled || existingGflab != nil {
            if !topLevel.isEmpty && topLevel.last?.trimmingCharacters(in: .whitespaces).isEmpty == false && updatedTables.isEmpty {
                topLevel.append("")
            } else if !updatedTables.isEmpty && updatedTables.last?.trimmingCharacters(in: .whitespaces).isEmpty == false {
                updatedTables.append("")
            }
            updatedTables.append("[model_providers.gflab]")
            updatedTables.append("name = \"\(tomlEscape(preservedName))\"")
            updatedTables.append("base_url = \"\(tomlEscape(baseURL))\"")
            updatedTables.append("wire_api = \"\(tomlEscape(preservedWireAPI))\"")
            if let resolvedKey, !resolvedKey.isEmpty {
                updatedTables.append("experimental_bearer_token = \"\(tomlEscape(resolvedKey))\"")
            }
            updatedTables.append("requires_openai_auth = true")
        }

        lines = topLevel + updatedTables
        var rendered = lines.joined(separator: "\n")
        if !rendered.hasSuffix("\n") {
            rendered += "\n"
        }

        // Verify resulting TOML parses cleanly via TOMLKit!
        let verified = try TOMLTable(string: rendered)
        if enabled {
            guard verified["model_provider"]?.tomlValue.string == "gflab",
                  verified["model_providers"]?.tomlValue.table?["gflab"]?.tomlValue.table?["base_url"]?.tomlValue.string == baseURL else {
                throw CoreError.invalidConfiguration("TOML 校验未通过：无法写入 [model_providers.gflab]")
            }
        }
        return rendered
    }

    private static func tomlEscape(_ value: String) -> String {
        value
            .replacingOccurrences(of: "\\", with: "\\\\")
            .replacingOccurrences(of: "\"", with: "\\\"")
    }

    fileprivate static func humanizeModelID(_ id: String) -> String {
        id.split(separator: "-")
            .map { part in
                let lower = part.lowercased()
                if lower == "gpt" { return "GPT" }
                if lower == "opl" { return "OPL" }
                return part.prefix(1).uppercased() + part.dropFirst()
            }
            .joined(separator: " ")
    }

    static func elapsedMs(since start: ContinuousClock.Instant) -> Int {
        let duration = ContinuousClock.now - start
        let ms = Double(duration.components.seconds) * 1_000.0
            + Double(duration.components.attoseconds) / 1_000_000_000_000_000.0
        return max(1, Int(ms.rounded()))
    }
}

// MARK: - 2. ClaudeCodeAdapter (~/.claude/settings.json)

public struct ClaudeCodeAdapter: AgentTargetAdapter {
    public let targetID: AgentTargetID = .claudeCode
    public let displayName: String = AgentTargetID.claudeCode.displayName
    public let environmentPaths: AgentEnvironmentPaths

    public init(environmentPaths: AgentEnvironmentPaths) {
        self.environmentPaths = environmentPaths
    }

    private var settingsURL: URL {
        environmentPaths.claudeHome.appendingPathComponent("settings.json")
    }

    public func detectInstalled() -> AgentInstallationStatus {
        let fm = FileManager.default
        let dirExists = fm.fileExists(atPath: environmentPaths.claudeHome.path)
        let binary = environmentPaths.findExecutable(named: "claude")
        let installed = dirExists || binary != nil

        var detected: [String] = []
        if dirExists { detected.append(environmentPaths.claudeHome.path) }
        if fm.fileExists(atPath: settingsURL.path) { detected.append(settingsURL.path) }

        let mode = currentRoutingMode()
        return AgentInstallationStatus(
            targetID: targetID,
            installed: installed,
            routingMode: mode,
            detectedPaths: detected,
            executablePath: binary?.path,
            summary: installed ? mode.displayTitle : "未检测到 ~/.claude 目录或 claude CLI"
        )
    }

    public func planDiff(context: AgentDistributionContext) throws -> AgentPlanDiff {
        let status = detectInstalled()
        let enabled = context.gatewayState.isAgentEnabled(targetID)
        let apiKey = resolvedKeyForApply(context: context)
        let models = context.gatewayState.effectiveModels(forGroupSlug: "claude")

        guard !enabled || apiKey != nil else {
            return AgentPlanDiff(
                targetID: targetID,
                targetName: displayName,
                installed: status.installed,
                desiredEnabled: enabled,
                requiredGroupSlug: "claude",
                maskedKeyPreview: "未配置",
                modelWhitelist: models,
                hasChanges: false,
                files: [],
                notes: ["缺少 Claude 分组 API Key，请先在 OPL Gateway 页面认领或创建密钥。"]
            )
        }

        let write = try buildPlannedWrite(context: context, enabled: enabled, apiKey: apiKey)
        let engine = AtomicFileBackupEngine(backupRootDirectory: context.environmentPaths.backupRootDirectory)
        let preview = engine.previewChanges(for: [write])
        return AgentPlanDiff(
            targetID: targetID,
            targetName: displayName,
            installed: status.installed,
            desiredEnabled: enabled,
            requiredGroupSlug: "claude",
            maskedKeyPreview: GatewayRedaction.maskSecret(apiKey),
            modelWhitelist: models,
            hasChanges: preview.hasChanges,
            files: preview.items,
            notes: [
                "幂等维护 settings.json 中 env.ANTHROPIC_BASE_URL 与 env.ANTHROPIC_AUTH_TOKEN",
                "完整保留 permissions、hooks、mcpServers 等全部未知配置与官方订阅凭据"
            ]
        )
    }

    public func applyAtomicallyWithBackup(context: AgentDistributionContext) throws -> AgentApplyResult {
        let enabled = context.gatewayState.isAgentEnabled(targetID)
        let apiKey = resolvedKeyForApply(context: context)
        if enabled && apiKey == nil {
            return AgentApplyResult(
                targetID: targetID,
                status: "skipped_missing_key",
                message: "缺少 Claude 分组 API Key，无法写入 ~/.claude/settings.json"
            )
        }
        let write = try buildPlannedWrite(context: context, enabled: enabled, apiKey: apiKey)
        let engine = AtomicFileBackupEngine(backupRootDirectory: context.environmentPaths.backupRootDirectory)
        let outcome = try engine.applyAtomically(
            targetID: targetID,
            writes: [write],
            faultInjector: context.faultInjector
        )
        if outcome.writtenPaths.isEmpty {
            return AgentApplyResult(
                targetID: targetID,
                status: "no_change",
                message: "Claude Code 配置已是最新状态"
            )
        }
        return AgentApplyResult(
            targetID: targetID,
            status: "applied",
            backupBatchID: outcome.batchID,
            backupDirectoryPath: outcome.backupDir?.path,
            writtenFiles: outcome.writtenPaths,
            message: enabled
                ? "已为 Claude Code 启用 OPL Gateway 模式（保留其余全部未知字段）"
                : "已将 Claude Code 切回官方订阅模式"
        )
    }

    public func rollbackLastBackup() throws -> AgentRollbackResult {
        let engine = AtomicFileBackupEngine(backupRootDirectory: environmentPaths.backupRootDirectory)
        return try engine.rollbackLatest(for: targetID)
    }

    public func verifyConnectivity(
        context: AgentDistributionContext,
        transport: GatewayHTTPTransport
    ) async -> AgentConnectivityReport {
        let start = ContinuousClock.now
        let origin = context.gatewayState.inferenceOrigin
        let endpoint = "\(origin)/v1/models"
        guard let key = resolveEffectiveClaudeKey(context: context) else {
            return AgentConnectivityReport(
                targetID: targetID,
                ok: false,
                latencyMs: 0,
                endpoint: endpoint,
                message: "未找到可用的 Claude 分组密钥"
            )
        }
        let client = OPLGatewayControlClient(
            controlBaseURL: context.gatewayState.controlBaseURL,
            inferenceOrigin: origin,
            transport: transport,
            requestTimeout: 10
        )
        do {
            let (models, actualEndpoint) = try await client.discoverModels(forGroupSlug: "claude", apiKey: key)
            let elapsed = CodexAdapter.elapsedMs(since: start)
            return AgentConnectivityReport(
                targetID: targetID,
                ok: true,
                httpStatus: 200,
                latencyMs: elapsed,
                endpoint: actualEndpoint,
                verifiedModels: models,
                message: "连通正常（\(models.count) 个可用模型，耗时 \(elapsed) ms）"
            )
        } catch let error as OPLGatewayControlError {
            let elapsed = CodexAdapter.elapsedMs(since: start)
            return AgentConnectivityReport(
                targetID: targetID,
                ok: false,
                httpStatus: error.status,
                latencyMs: elapsed,
                endpoint: endpoint,
                message: error.message
            )
        } catch {
            let elapsed = CodexAdapter.elapsedMs(since: start)
            return AgentConnectivityReport(
                targetID: targetID,
                ok: false,
                latencyMs: elapsed,
                endpoint: endpoint,
                message: error.localizedDescription
            )
        }
    }

    private func currentRoutingMode() -> AgentRoutingMode {
        guard FileManager.default.fileExists(atPath: settingsURL.path),
              let data = try? Data(contentsOf: settingsURL),
              let root = try? JSONSerialization.jsonObject(with: data) as? [String: Any] else {
            return FileManager.default.fileExists(atPath: environmentPaths.claudeHome.path)
                ? .officialSubscription
                : .unconfigured
        }
        let env = root["env"] as? [String: Any]
        if let baseURL = env?["ANTHROPIC_BASE_URL"] as? String,
           let token = env?["ANTHROPIC_AUTH_TOKEN"] as? String,
           !baseURL.isEmpty, !token.isEmpty {
            return .gatewayActive
        }
        return .officialSubscription
    }

    private func existingSameOriginClaudeKey(inferenceOrigin: String) -> String? {
        guard FileManager.default.fileExists(atPath: settingsURL.path),
              let data = try? Data(contentsOf: settingsURL),
              let root = try? JSONSerialization.jsonObject(with: data) as? [String: Any],
              let env = root["env"] as? [String: Any],
              let baseURL = env["ANTHROPIC_BASE_URL"] as? String,
              let token = env["ANTHROPIC_AUTH_TOKEN"] as? String else {
            return nil
        }
        let normalizedBase = baseURL.trimmingCharacters(in: .whitespacesAndNewlines)
            .trimmingCharacters(in: CharacterSet(charactersIn: "/")).lowercased()
        let expectedOrigin = inferenceOrigin.trimmingCharacters(in: .whitespacesAndNewlines)
            .trimmingCharacters(in: CharacterSet(charactersIn: "/")).lowercased()
        let trimmedToken = token.trimmingCharacters(in: .whitespacesAndNewlines)
        guard normalizedBase == expectedOrigin, !trimmedToken.isEmpty else {
            return nil
        }
        return trimmedToken
    }

    private func resolvedKeyForApply(context: AgentDistributionContext) -> String? {
        if context.preserveExistingTargetKeys,
           let preserved = existingSameOriginClaudeKey(inferenceOrigin: context.gatewayState.inferenceOrigin) {
            return preserved
        }
        return context.key(forGroupSlug: "claude")
    }

    private func resolveEffectiveClaudeKey(context: AgentDistributionContext) -> String? {
        if let key = context.key(forGroupSlug: "claude") {
            return key
        }
        if FileManager.default.fileExists(atPath: settingsURL.path),
           let data = try? Data(contentsOf: settingsURL),
           let root = try? JSONSerialization.jsonObject(with: data) as? [String: Any],
           let env = root["env"] as? [String: Any],
           let token = env["ANTHROPIC_AUTH_TOKEN"] as? String,
           !token.isEmpty {
            return token
        }
        return nil
    }

    private func buildPlannedWrite(
        context: AgentDistributionContext,
        enabled: Bool,
        apiKey: String?
    ) throws -> PlannedFileWrite {
        let fm = FileManager.default
        var root: [String: Any] = [:]
        let hadOriginalEnvKey: Bool
        if fm.fileExists(atPath: settingsURL.path) {
            let raw = try Data(contentsOf: settingsURL)
            if !raw.isEmpty {
                guard let parsed = try JSONSerialization.jsonObject(with: raw) as? [String: Any] else {
                    throw CoreError.invalidConfiguration("~/.claude/settings.json 顶层必须是 JSON 对象")
                }
                root = parsed
            }
            hadOriginalEnvKey = root["env"] != nil
        } else {
            hadOriginalEnvKey = false
        }

        var envDict: [String: Any] = [:]
        if let existingEnv = root["env"] {
            guard let castEnv = existingEnv as? [String: Any] else {
                throw CoreError.invalidConfiguration("~/.claude/settings.json 中的 env 字段必须是对象")
            }
            envDict = castEnv
        }

        let gatewayOrigin = context.gatewayState.inferenceOrigin
        if enabled, let apiKey {
            envDict["ANTHROPIC_BASE_URL"] = gatewayOrigin
            envDict["ANTHROPIC_AUTH_TOKEN"] = apiKey
            root["env"] = envDict
        } else {
            envDict.removeValue(forKey: "ANTHROPIC_BASE_URL")
            envDict.removeValue(forKey: "ANTHROPIC_AUTH_TOKEN")
            if envDict.isEmpty && !hadOriginalEnvKey {
                root.removeValue(forKey: "env")
            } else if envDict.isEmpty {
                root.removeValue(forKey: "env")
            } else {
                root["env"] = envDict
            }
        }

        let rendered = try JSONSerialization.data(
            withJSONObject: root,
            options: [.prettyPrinted, .sortedKeys, .withoutEscapingSlashes]
        ) + Data([0x0A])
        let masked = GatewayRedaction.maskSecret(apiKey)
        return PlannedFileWrite(
            targetURL: settingsURL,
            data: rendered,
            permissions: 0o600,
            summary: enabled
                ? "写入 env.ANTHROPIC_BASE_URL=\(gatewayOrigin) 与 env.ANTHROPIC_AUTH_TOKEN=\(masked)"
                : "移除网关环境变量，恢复 Claude 官方订阅登录态"
        )
    }
}

// MARK: - 3. DeepSeekHarnessAdapter (~/.dsh/.credentials.yaml + profiles/*/cordis.patch.yml)

public struct DeepSeekHarnessAdapter: AgentTargetAdapter {
    public static let standardProfiles = ["desktop", "web", "headless", "acp"]

    public let targetID: AgentTargetID = .deepSeekHarness
    public let displayName: String = AgentTargetID.deepSeekHarness.displayName
    public let environmentPaths: AgentEnvironmentPaths

    public init(environmentPaths: AgentEnvironmentPaths) {
        self.environmentPaths = environmentPaths
    }

    private var credentialsURL: URL {
        environmentPaths.dshHome.appendingPathComponent(".credentials.yaml")
    }

    private var profilesRootURL: URL {
        environmentPaths.dshHome.appendingPathComponent("profiles", isDirectory: true)
    }

    public func detectInstalled() -> AgentInstallationStatus {
        let fm = FileManager.default
        let dirExists = fm.fileExists(atPath: environmentPaths.dshHome.path)
        let binary = environmentPaths.findExecutable(named: "dsh")
        let installed = dirExists || binary != nil

        var detected: [String] = []
        if dirExists { detected.append(environmentPaths.dshHome.path) }
        if fm.fileExists(atPath: credentialsURL.path) { detected.append(credentialsURL.path) }
        for profile in Self.standardProfiles {
            let patchURL = profilesRootURL.appendingPathComponent(profile).appendingPathComponent("cordis.patch.yml")
            if fm.fileExists(atPath: patchURL.path) {
                detected.append(patchURL.path)
            }
        }

        let mode = currentRoutingMode()
        return AgentInstallationStatus(
            targetID: targetID,
            installed: installed,
            routingMode: mode,
            detectedPaths: detected,
            executablePath: binary?.path,
            summary: installed ? mode.displayTitle : "未检测到 ~/.dsh 目录或 dsh CLI"
        )
    }

    public func planDiff(context: AgentDistributionContext) throws -> AgentPlanDiff {
        let status = detectInstalled()
        let enabled = context.gatewayState.isAgentEnabled(targetID)
        let apiKey = resolvedKeyForApply(context: context)
        let models = resolvedDeepSeekModels(from: context)

        guard !enabled || apiKey != nil else {
            return AgentPlanDiff(
                targetID: targetID,
                targetName: displayName,
                installed: status.installed,
                desiredEnabled: enabled,
                requiredGroupSlug: "deepseek",
                maskedKeyPreview: "未配置",
                modelWhitelist: models,
                hasChanges: false,
                files: [],
                notes: ["缺少 DeepSeek 分组 API Key，请先在 OPL Gateway 页面认领或创建密钥。"]
            )
        }

        let writes = try buildPlannedWrites(context: context, enabled: enabled, apiKey: apiKey, models: models)
        let engine = AtomicFileBackupEngine(backupRootDirectory: context.environmentPaths.backupRootDirectory)
        let preview = engine.previewChanges(for: writes)

        return AgentPlanDiff(
            targetID: targetID,
            targetName: displayName,
            installed: status.installed,
            desiredEnabled: enabled,
            requiredGroupSlug: "deepseek",
            maskedKeyPreview: GatewayRedaction.maskSecret(apiKey),
            modelWhitelist: models,
            hasChanges: preview.hasChanges,
            files: preview.items,
            notes: [
                "无损维护 ~/.dsh/.credentials.yaml (0600, version: 1, refs.DEEPSEEK_API_KEY) 并保留 records 官方登录授权",
                "幂等维护各已存在或标准 profile 的 cordis.patch.yml (@deepseek-ai/dsh-llm-deepseek-api-key, systemPromptUpdate: in-history)"
            ]
        )
    }

    public func applyAtomicallyWithBackup(context: AgentDistributionContext) throws -> AgentApplyResult {
        let enabled = context.gatewayState.isAgentEnabled(targetID)
        let apiKey = resolvedKeyForApply(context: context)
        if enabled && apiKey == nil {
            return AgentApplyResult(
                targetID: targetID,
                status: "skipped_missing_key",
                message: "缺少 DeepSeek 分组 API Key，无法写入 ~/.dsh 配置"
            )
        }
        let models = resolvedDeepSeekModels(from: context)
        let writes = try buildPlannedWrites(context: context, enabled: enabled, apiKey: apiKey, models: models)
        let engine = AtomicFileBackupEngine(backupRootDirectory: context.environmentPaths.backupRootDirectory)
        let outcome = try engine.applyAtomically(
            targetID: targetID,
            writes: writes,
            faultInjector: context.faultInjector
        )
        if outcome.writtenPaths.isEmpty {
            return AgentApplyResult(
                targetID: targetID,
                status: "no_change",
                message: "DeepSeek Harness 配置已是最新状态"
            )
        }
        return AgentApplyResult(
            targetID: targetID,
            status: "applied",
            backupBatchID: outcome.batchID,
            backupDirectoryPath: outcome.backupDir?.path,
            writtenFiles: outcome.writtenPaths,
            message: enabled
                ? "已同步 DeepSeek Harness 凭据与 \(writes.count - 1) 个 profile 网关补丁"
                : "已暂停 DeepSeek Harness 网关补丁并切回官方账户模式"
        )
    }

    public func rollbackLastBackup() throws -> AgentRollbackResult {
        let engine = AtomicFileBackupEngine(backupRootDirectory: environmentPaths.backupRootDirectory)
        return try engine.rollbackLatest(for: targetID)
    }

    public func verifyConnectivity(
        context: AgentDistributionContext,
        transport: GatewayHTTPTransport
    ) async -> AgentConnectivityReport {
        let start = ContinuousClock.now
        let origin = context.gatewayState.inferenceOrigin
        let endpoint = "\(origin)/v1/models"
        guard let key = resolveEffectiveDeepSeekKey(context: context) else {
            return AgentConnectivityReport(
                targetID: targetID,
                ok: false,
                latencyMs: 0,
                endpoint: endpoint,
                message: "未找到可用的 DeepSeek 分组密钥"
            )
        }
        let client = OPLGatewayControlClient(
            controlBaseURL: context.gatewayState.controlBaseURL,
            inferenceOrigin: origin,
            transport: transport,
            requestTimeout: 10
        )
        do {
            let (models, actualEndpoint) = try await client.discoverModels(forGroupSlug: "deepseek", apiKey: key)
            let elapsed = CodexAdapter.elapsedMs(since: start)
            return AgentConnectivityReport(
                targetID: targetID,
                ok: true,
                httpStatus: 200,
                latencyMs: elapsed,
                endpoint: actualEndpoint,
                verifiedModels: models,
                message: "连通正常（\(models.count) 个可用模型，耗时 \(elapsed) ms）"
            )
        } catch let error as OPLGatewayControlError {
            let elapsed = CodexAdapter.elapsedMs(since: start)
            return AgentConnectivityReport(
                targetID: targetID,
                ok: false,
                httpStatus: error.status,
                latencyMs: elapsed,
                endpoint: endpoint,
                message: error.message
            )
        } catch {
            let elapsed = CodexAdapter.elapsedMs(since: start)
            return AgentConnectivityReport(
                targetID: targetID,
                ok: false,
                latencyMs: elapsed,
                endpoint: endpoint,
                message: error.localizedDescription
            )
        }
    }

    // MARK: - YAML Lossless Patching Helpers

    private func resolvedDeepSeekModels(from context: AgentDistributionContext) -> [String] {
        var models = context.gatewayState.effectiveModels(forGroupSlug: "deepseek")
        if !models.contains("deepseek-flash") && models.isEmpty {
            models = ["deepseek-flash"]
        }
        return models
    }

    private func targetProfileDirectories() -> [URL] {
        let fm = FileManager.default
        let existing = Self.standardProfiles
            .map { profilesRootURL.appendingPathComponent($0, isDirectory: true) }
            .filter { fm.fileExists(atPath: $0.path) }
        if !existing.isEmpty {
            return existing
        }
        return Self.standardProfiles.map { profilesRootURL.appendingPathComponent($0, isDirectory: true) }
    }

    private func currentRoutingMode() -> AgentRoutingMode {
        let fm = FileManager.default
        guard fm.fileExists(atPath: credentialsURL.path),
              let credText = try? String(contentsOf: credentialsURL, encoding: .utf8) else {
            return fm.fileExists(atPath: environmentPaths.dshHome.path) ? .officialSubscription : .unconfigured
        }
        let hasRef = credText.contains("DEEPSEEK_API_KEY:")
        let anyGatewayPatch = Self.standardProfiles.contains { profile in
            let url = profilesRootURL.appendingPathComponent(profile).appendingPathComponent("cordis.patch.yml")
            guard let text = try? String(contentsOf: url, encoding: .utf8) else { return false }
            return text.contains("@deepseek-ai/dsh-llm-deepseek-api-key") && text.contains("baseURL:")
        }
        if hasRef && anyGatewayPatch {
            return .gatewayActive
        }
        return .officialSubscription
    }

    private func existingCredentialsDeepSeekKey() -> String? {
        guard let text = try? String(contentsOf: credentialsURL, encoding: .utf8) else {
            return nil
        }
        for line in text.components(separatedBy: "\n") {
            let trimmed = line.trimmingCharacters(in: .whitespaces)
            if trimmed.hasPrefix("DEEPSEEK_API_KEY:") {
                var value = String(trimmed.dropFirst("DEEPSEEK_API_KEY:".count))
                    .trimmingCharacters(in: .whitespaces)
                if (value.hasPrefix("\"") && value.hasSuffix("\"")) || (value.hasPrefix("'") && value.hasSuffix("'")) {
                    value = String(value.dropFirst().dropLast())
                }
                if !value.isEmpty { return value }
            }
        }
        return nil
    }

    private func resolvedKeyForApply(context: AgentDistributionContext) -> String? {
        if context.preserveExistingTargetKeys,
           currentRoutingMode() == .gatewayActive,
           let preserved = existingCredentialsDeepSeekKey() {
            return preserved
        }
        return context.key(forGroupSlug: "deepseek")
    }

    private func resolveEffectiveDeepSeekKey(context: AgentDistributionContext) -> String? {
        if let fromVault = context.key(forGroupSlug: "deepseek") {
            return fromVault
        }
        return existingCredentialsDeepSeekKey()
    }

    private func buildPlannedWrites(
        context: AgentDistributionContext,
        enabled: Bool,
        apiKey: String?,
        models: [String]
    ) throws -> [PlannedFileWrite] {
        var writes: [PlannedFileWrite] = []
        let fm = FileManager.default

        let originalCreds = fm.fileExists(atPath: credentialsURL.path)
            ? try String(contentsOf: credentialsURL, encoding: .utf8)
            : ""
        let updatedCreds = try Self.updateCredentialsYAML(
            original: originalCreds,
            apiKey: enabled ? apiKey : nil
        )
        writes.append(PlannedFileWrite(
            targetURL: credentialsURL,
            data: Data(updatedCreds.utf8),
            permissions: 0o600,
            summary: enabled
                ? "写入 refs.DEEPSEEK_API_KEY = \(GatewayRedaction.maskSecret(apiKey))（0600 权限，保留其他凭据）"
                : "从 refs 中移除受管 DEEPSEEK_API_KEY（保留官方账号授权记录）"
        ))

        let baseURL = "\(context.gatewayState.inferenceOrigin)/v1"
        for profileDir in targetProfileDirectories() {
            let patchURL = profileDir.appendingPathComponent("cordis.patch.yml")
            let originalPatch = fm.fileExists(atPath: patchURL.path)
                ? try String(contentsOf: patchURL, encoding: .utf8)
                : ""
            let updatedPatch = Self.updateCordisPatchYAML(
                original: originalPatch,
                enabled: enabled,
                baseURL: baseURL,
                models: models,
                profileName: profileDir.lastPathComponent
            )
            writes.append(PlannedFileWrite(
                targetURL: patchURL,
                data: Data(updatedPatch.utf8),
                permissions: 0o600,
                summary: enabled
                    ? "配置 profile[\(profileDir.lastPathComponent)] @deepseek-ai/dsh-llm-deepseek-api-key (\(models.joined(separator: ", ")))"
                    : "移除 profile[\(profileDir.lastPathComponent)] 网关覆盖，恢复默认官方路由"
            ))
        }

        return writes
    }

    /// Losslessly updates `$DSH_HOME/.credentials.yaml` (`version: 1`, `refs.DEEPSEEK_API_KEY`),
    /// preserving comments, `records:` blocks, other `refs:` keys, and upgrading flat pre-release files if encountered.
    static func updateCredentialsYAML(original: String, apiKey: String?) throws -> String {
        let trimmedAll = original.trimmingCharacters(in: .whitespacesAndNewlines)
        if trimmedAll.isEmpty {
            guard let apiKey, !apiKey.isEmpty else {
                return "version: 1\nrefs: {}\n"
            }
            return "version: 1\nrefs:\n  DEEPSEEK_API_KEY: \(yamlScalar(apiKey))\n"
        }

        var lines = original.components(separatedBy: "\n")
        if lines.last == "" { lines.removeLast() }

        // Check if flat pre-release layout (no `version:` and no `refs:`)
        let hasVersion = lines.contains { $0.range(of: #"^version\s*:"#, options: .regularExpression) != nil }
        let hasRefs = lines.contains { $0.range(of: #"^refs\s*:"#, options: .regularExpression) != nil }
        if !hasVersion && !hasRefs {
            // Migrate flat entries under version: 1 / refs:
            let indented = lines.map { $0.isEmpty ? "" : "  \($0)" }
            lines = ["version: 1", "refs:"] + indented
        } else if !hasVersion {
            lines.insert("version: 1", at: 0)
        }

        // Locate `refs:` top-level block
        var refsHeaderIndex: Int?
        for (i, line) in lines.enumerated() {
            if line.range(of: #"^refs\s*:"#, options: .regularExpression) != nil {
                refsHeaderIndex = i
                break
            }
        }

        if let rIdx = refsHeaderIndex {
            // Check if `refs: {}` inline empty map
            let headerTail = lines[rIdx].replacingOccurrences(
                of: #"^refs\s*:\s*"#,
                with: "",
                options: .regularExpression
            ).trimmingCharacters(in: .whitespaces)
            if headerTail == "{}" || headerTail == "null" || headerTail == "~" {
                if let apiKey, !apiKey.isEmpty {
                    lines[rIdx] = "refs:"
                    lines.insert("  DEEPSEEK_API_KEY: \(yamlScalar(apiKey))", at: rIdx + 1)
                }
                return lines.joined(separator: "\n") + "\n"
            }

            var blockEnd = rIdx + 1
            while blockEnd < lines.count {
                let candidate = lines[blockEnd]
                let trimmed = candidate.trimmingCharacters(in: .whitespaces)
                if !trimmed.isEmpty && !trimmed.hasPrefix("#") && !candidate.hasPrefix(" ") && !candidate.hasPrefix("\t") {
                    break
                }
                blockEnd += 1
            }

            var replaced = false
            var newBlock: [String] = []
            for idx in (rIdx + 1)..<blockEnd {
                let line = lines[idx]
                if line.range(of: #"^\s+DEEPSEEK_API_KEY\s*:"#, options: .regularExpression) != nil {
                    if let apiKey, !apiKey.isEmpty, !replaced {
                        newBlock.append("  DEEPSEEK_API_KEY: \(yamlScalar(apiKey))")
                        replaced = true
                    }
                    continue
                }
                newBlock.append(line)
            }
            if let apiKey, !apiKey.isEmpty, !replaced {
                let insertPos = newBlock.lastIndex(where: { !$0.trimmingCharacters(in: .whitespaces).isEmpty })
                    .map { $0 + 1 } ?? 0
                newBlock.insert("  DEEPSEEK_API_KEY: \(yamlScalar(apiKey))", at: insertPos)
            }

            let hasRemainingRefEntries = newBlock.contains {
                let t = $0.trimmingCharacters(in: .whitespaces)
                return !t.isEmpty && !t.hasPrefix("#")
            }
            if !hasRemainingRefEntries && apiKey == nil {
                lines[rIdx] = "refs: {}"
                lines.replaceSubrange((rIdx + 1)..<blockEnd, with: newBlock.filter { $0.trimmingCharacters(in: .whitespaces).hasPrefix("#") })
            } else {
                lines.replaceSubrange((rIdx + 1)..<blockEnd, with: newBlock)
            }
        } else if let apiKey, !apiKey.isEmpty {
            lines.append("refs:")
            lines.append("  DEEPSEEK_API_KEY: \(yamlScalar(apiKey))")
        }

        return lines.joined(separator: "\n") + "\n"
    }

    /// Surgically patches top-level YAML sequence items `- id: llm-deepseek` and `- id: agent-default-model`
    /// in `cordis.patch.yml`, keeping all other sequence items, `!!js` expressions, and comments intact.
    static func updateCordisPatchYAML(
        original: String,
        enabled: Bool,
        baseURL: String,
        models: [String],
        profileName: String = "web"
    ) -> String {
        let effectiveModels = models.isEmpty ? ["deepseek-flash"] : models
        let primaryModel = effectiveModels.contains("deepseek-flash") ? "deepseek-flash" : effectiveModels[0]

        let managedIDs: Set<String> = ["llm-deepseek", "agent-default-model"]
        let blocks = splitTopLevelSequenceBlocks(yaml: original)
        let hadDefaultModelBlock = blocks.contains { extractTopLevelItemID(from: $0) == "agent-default-model" }

        var preservedBlocks: [String] = []
        for block in blocks {
            if let id = extractTopLevelItemID(from: block), managedIDs.contains(id) {
                continue
            }
            let trimmed = block.trimmingCharacters(in: .whitespacesAndNewlines)
            if !trimmed.isEmpty {
                preservedBlocks.append(block.replacingOccurrences(of: #"\n+$"#, with: "", options: .regularExpression))
            }
        }

        if enabled {
            var modelLines: [String] = []
            for modelID in effectiveModels {
                let displayName = modelID == "deepseek-flash"
                    ? "DeepSeek-V4.1-Flash"
                    : CodexAdapter.humanizeModelID(modelID)
                modelLines.append("      - id: \(yamlScalar(modelID))")
                modelLines.append("        name: \(yamlScalar(displayName))")
                modelLines.append("        contextWindow: 1048576")
                modelLines.append("        inputModalities:")
                modelLines.append("          - text")
                modelLines.append("          - image")
                modelLines.append("        systemPromptUpdate: in-history")
            }

            let retryPolicyLines = [
                "    retryPolicy:",
                "      mode: normal",
                "      retryableCodes:",
                "        - EMPTY_RESPONSE",
                "        - RATE_LIMIT",
                "        - SERVER",
                "        - TIMEOUT",
                "        - TRANSPORT",
                "        - MALFORMED_RESPONSE",
                "        - STREAM_CLOSED"
            ]

            let llmBlock = ([
                "- id: llm-deepseek",
                "  name: '@deepseek-ai/dsh-llm-deepseek-api-key'",
                "  config:",
                "    apiKeyEnv: DEEPSEEK_API_KEY",
                "    baseURL: \(yamlScalar(baseURL))",
                "    reasoningEffort: high",
                "    models:"
            ] + modelLines + retryPolicyLines).joined(separator: "\n")

            preservedBlocks.append(llmBlock)

            if profileName != "desktop" || hadDefaultModelBlock {
                let defaultModelBlock = [
                    "- id: agent-default-model",
                    "  name: '@deepseek-ai/dsh-agent-default-model'",
                    "  config:",
                    "    provider: deepseek-official",
                    "    model: \(yamlScalar(primaryModel))"
                ].joined(separator: "\n")
                preservedBlocks.append(defaultModelBlock)
            }
        }

        if preservedBlocks.isEmpty {
            return "[]\n"
        }
        return preservedBlocks.joined(separator: "\n\n") + "\n"
    }

    private static func splitTopLevelSequenceBlocks(yaml: String) -> [String] {
        let trimmed = yaml.trimmingCharacters(in: .whitespacesAndNewlines)
        if trimmed.isEmpty || trimmed == "[]" {
            return []
        }
        let lines = yaml.components(separatedBy: "\n")
        var blocks: [String] = []
        var current: [String] = []
        var seenFirstItem = false

        for line in lines {
            if line.hasPrefix("- ") || line == "-" {
                if seenFirstItem && !current.isEmpty {
                    blocks.append(current.joined(separator: "\n"))
                    current = []
                }
                seenFirstItem = true
            }
            current.append(line)
        }
        if !current.isEmpty {
            blocks.append(current.joined(separator: "\n"))
        }
        return blocks
    }

    private static func extractTopLevelItemID(from block: String) -> String? {
        for line in block.components(separatedBy: "\n") {
            if let match = line.range(of: #"^(?:-\s+id|  id)\s*:\s*([^\s#]+)"#, options: .regularExpression) {
                let text = String(line[match])
                let parts = text.components(separatedBy: ":")
                guard parts.count >= 2 else { continue }
                var val = parts.dropFirst().joined(separator: ":").trimmingCharacters(in: .whitespaces)
                if (val.hasPrefix("'") && val.hasSuffix("'")) || (val.hasPrefix("\"") && val.hasSuffix("\"")) {
                    val = String(val.dropFirst().dropLast())
                }
                return val
            }
            if !line.hasPrefix("-") && !line.hasPrefix(" ") && !line.trimmingCharacters(in: .whitespaces).hasPrefix("#") && !line.trimmingCharacters(in: .whitespaces).isEmpty {
                break
            }
        }
        return nil
    }

    private static func yamlScalar(_ raw: String) -> String {
        if raw.range(of: #"^[A-Za-z0-9._/-]+$"#, options: .regularExpression) != nil,
           !["true", "false", "null", "yes", "no"].contains(raw.lowercased()) {
            return raw
        }
        let escaped = raw.replacingOccurrences(of: "'", with: "''")
        return "'\(escaped)'"
    }
}
