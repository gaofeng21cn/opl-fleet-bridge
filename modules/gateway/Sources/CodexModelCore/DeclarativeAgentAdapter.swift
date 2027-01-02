import Foundation

/// Shared execution helpers across all 5 gateway agent adapters (replaces ~600 lines of repeated
/// planDiff / applyAtomicallyWithBackup / rollbackLatest / verifyConnectivity boilerplate).
enum AgentAdapterSupport {
    static func elapsedMs(since start: ContinuousClock.Instant) -> Int {
        let components = start.duration(to: .now).components
        return max(0, Int(components.seconds * 1000) + Int(components.attoseconds / 1_000_000_000_000_000))
    }

    static func rollbackLatest(targetID: AgentTargetID, environmentPaths: AgentEnvironmentPaths) throws -> AgentRollbackResult {
        try AtomicFileBackupEngine(backupRootDirectory: environmentPaths.backupRootDirectory).rollbackLatest(for: targetID)
    }

    static func missingKeyDiff(
        adapter: AgentTargetAdapter,
        installed: Bool,
        enabled: Bool,
        groupSlug: String,
        models: [String],
        note: String
    ) -> AgentPlanDiff {
        AgentPlanDiff(
            targetID: adapter.targetID,
            targetName: adapter.displayName,
            installed: installed,
            desiredEnabled: enabled,
            requiredGroupSlug: groupSlug,
            maskedKeyPreview: "未配置",
            modelWhitelist: models,
            hasChanges: false,
            files: [],
            notes: [note]
        )
    }

    static func planDiff(
        adapter: AgentTargetAdapter,
        context: AgentDistributionContext,
        installed: Bool,
        enabled: Bool,
        groupSlug: String,
        maskedKey: String,
        models: [String],
        writes: [PlannedFileWrite],
        notes: [String]
    ) -> AgentPlanDiff {
        let preview = AtomicFileBackupEngine(backupRootDirectory: context.environmentPaths.backupRootDirectory)
            .previewChanges(for: writes)
        return AgentPlanDiff(
            targetID: adapter.targetID,
            targetName: adapter.displayName,
            installed: installed,
            desiredEnabled: enabled,
            requiredGroupSlug: groupSlug,
            maskedKeyPreview: maskedKey,
            modelWhitelist: models,
            hasChanges: preview.hasChanges,
            files: preview.items,
            notes: notes
        )
    }

    static func apply(
        targetID: AgentTargetID,
        context: AgentDistributionContext,
        writes: [PlannedFileWrite],
        noChangeMessage: String,
        appliedMessage: String
    ) throws -> AgentApplyResult {
        let outcome = try AtomicFileBackupEngine(backupRootDirectory: context.environmentPaths.backupRootDirectory)
            .applyAtomically(targetID: targetID, writes: writes, faultInjector: context.faultInjector)
        if outcome.writtenPaths.isEmpty {
            return AgentApplyResult(targetID: targetID, status: "no_change", message: noChangeMessage)
        }
        return AgentApplyResult(
            targetID: targetID,
            status: "applied",
            backupBatchID: outcome.batchID,
            backupDirectoryPath: outcome.backupDir?.path,
            writtenFiles: outcome.writtenPaths,
            message: appliedMessage
        )
    }

    static func verifyGroupConnectivity(
        targetID: AgentTargetID,
        groupSlug: String,
        endpointPath: String,
        apiKey: String?,
        missingKeyMessage: String,
        context: AgentDistributionContext,
        transport: GatewayHTTPTransport,
        wrapperSelfTest: (ok: Bool, detail: String, present: Bool)? = nil,
        successMessage: ([String], Int) -> String,
        wrapperFailureMessage: ((String) -> String)? = nil
    ) async -> AgentConnectivityReport {
        let start = ContinuousClock.now
        let origin = context.gatewayState.inferenceOrigin
        let endpoint = "\(origin)\(endpointPath)"
        let acpFlag = wrapperSelfTest.flatMap { $0.present ? $0.ok : nil }
        guard let apiKey else {
            return AgentConnectivityReport(targetID: targetID, ok: false, latencyMs: 0, endpoint: endpoint, message: missingKeyMessage)
        }
        let client = OPLGatewayControlClient(
            controlBaseURL: context.gatewayState.controlBaseURL,
            inferenceOrigin: origin,
            transport: transport,
            requestTimeout: 10
        )
        do {
            let (models, actualEndpoint) = try await client.discoverModels(forGroupSlug: groupSlug, apiKey: apiKey)
            let elapsed = elapsedMs(since: start)
            let ok = wrapperSelfTest.map { $0.ok || !$0.present } ?? true
            let msg = ok ? successMessage(models, elapsed) : (wrapperFailureMessage?(wrapperSelfTest!.detail) ?? wrapperSelfTest!.detail)
            return AgentConnectivityReport(
                targetID: targetID, ok: ok, httpStatus: 200, latencyMs: elapsed,
                endpoint: actualEndpoint, verifiedModels: models,
                acpConvergenceVerified: acpFlag, message: msg
            )
        } catch let error as OPLGatewayControlError {
            return AgentConnectivityReport(targetID: targetID, ok: false, httpStatus: error.status, latencyMs: elapsedMs(since: start), endpoint: endpoint, acpConvergenceVerified: acpFlag, message: error.message)
        } catch {
            return AgentConnectivityReport(targetID: targetID, ok: false, latencyMs: elapsedMs(since: start), endpoint: endpoint, acpConvergenceVerified: acpFlag, message: error.localizedDescription)
        }
    }
}
