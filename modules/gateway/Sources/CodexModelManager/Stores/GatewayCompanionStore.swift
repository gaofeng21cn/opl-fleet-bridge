import CodexModelCore
import Foundation
import BridgePanels
import SwiftUI

@MainActor
final class GatewayCompanionStore: ObservableObject {
    @Published private(set) var state: GatewayMetadataState
    @Published private(set) var isSignedIn: Bool
    @Published private(set) var localOplReusable: Bool
    @Published private(set) var pending2FAToken: String?
    @Published private(set) var installationStatuses: [AgentTargetID: AgentInstallationStatus] = [:]
    @Published private(set) var planDiffs: [AgentTargetID: AgentPlanDiff] = [:]
    @Published private(set) var connectivityReports: [AgentTargetID: AgentConnectivityReport] = [:]

    @Published private(set) var isSigningIn = false
    @Published private(set) var isRefreshingGateway = false
    @Published private(set) var isProbingModels = false
    @Published private(set) var activeGroupOperation: String?
    @Published private(set) var activeAgentOperations: Set<AgentTargetID> = []
    @Published private(set) var isApplyingAllAgents = false
    @Published private(set) var isCheckingAllAgents = false
    @Published private(set) var isSyncingModelChanges = false

    @Published var statusBannerMessage: String?
    @Published var errorMessage: String?
    @Published var previewingDiff: AgentPlanDiff?

    var onOpenMainWindowRequest: (() -> Void)?

    let configurationURL: URL
    let secretStore: GatewaySecretStore
    let metadataStore: GatewayMetadataStore
    let transport: GatewayHTTPTransport
    private let environmentPathsOverride: AgentEnvironmentPaths?
    private let fleetBridgeBus: FleetBridgeBus?
    private let includePlanDiffsByDefault: Bool
    private var bridgeActionTask: Task<Void, Never>?

    var hasPendingModelChanges: Bool {
        !state.pendingModelChanges.isEmpty
    }

    var installedAgentCount: Int {
        installationStatuses.values.filter(\.installed).count
    }

    var gatewayActiveAgentCount: Int {
        installationStatuses.values.filter { $0.installed && $0.routingMode == .gatewayActive }.count
    }

    private var bridgeWatcher: FleetBridgeDirectoryWatcher?

    private var effectiveHomeDirectory: URL {
        environmentPathsOverride?.homeDirectory ?? AgentEnvironmentPaths.resolvedHomeDirectory()
    }

    init(
        configurationURL: URL = AppConfiguration.defaultURL,
        secretStore: GatewaySecretStore? = nil,
        transport: GatewayHTTPTransport = URLSessionGatewayTransport(),
        environmentPathsOverride: AgentEnvironmentPaths? = nil,
        fleetBridgeBus: FleetBridgeBus? = nil,
        listenForBridgeActions: Bool = true,
        includePlanDiffs: Bool = false
    ) {
        let resolvedSecretStore = secretStore
            ?? FileBackedGatewaySecretStore.defaultStore(forConfigurationURL: configurationURL)
        self.configurationURL = configurationURL
        self.secretStore = resolvedSecretStore
        self.metadataStore = GatewayMetadataStore(
            fileURL: GatewayMetadataState.defaultURL(forConfigurationURL: configurationURL)
        )
        self.transport = transport
        self.environmentPathsOverride = environmentPathsOverride
        self.includePlanDiffsByDefault = includePlanDiffs
        if let fleetBridgeBus {
            self.fleetBridgeBus = fleetBridgeBus
        } else if configurationURL.standardizedFileURL == AppConfiguration.defaultURL.standardizedFileURL {
            self.fleetBridgeBus = FleetBridgeBus()
        } else {
            self.fleetBridgeBus = nil
        }
        let homeURL = environmentPathsOverride?.homeDirectory ?? AgentEnvironmentPaths.resolvedHomeDirectory()
        let initial = self.metadataStore.load()
        self.state = initial
        self.isSignedIn = resolvedSecretStore.hasSession()
        self.localOplReusable = OPLGatewayCoordinator.hasReusableLocalOPLSession(homeDirectory: homeURL)
        reloadLocalSnapshots(includePlanDiffs: includePlanDiffs)
        if listenForBridgeActions { startBridgeActionLoopIfNeeded() }
    }

    private func startBridgeActionLoopIfNeeded() {
        guard let bus = fleetBridgeBus, bridgeWatcher == nil else { return }
        bridgeWatcher = FleetBridgeDirectoryWatcher(bus: bus) { [weak self] in
            self?.drainBridgeActionsIfNeeded()
        }
        drainBridgeActionsIfNeeded()
    }

    private func drainBridgeActionsIfNeeded() {
        guard bridgeActionTask == nil, let bus = fleetBridgeBus, bus.hasPendingActions(for: .gateway) else { return }
        bridgeActionTask = Task { [weak self] in
            while !Task.isCancelled, let self {
                let count = try? await bus.processActions(for: .gateway) { command in
                    try await self.receiveBridgeAction(command)
                }
                guard let count, count > 0 else { break }
            }
            self?.bridgeActionTask = nil
        }
    }

    private func receiveBridgeAction(_ command: FleetBridgeActionCommand) async throws {
        guard !isSigningIn, !isRefreshingGateway, !isProbingModels, !isApplyingAllAgents,
              !isCheckingAllAgents, !isSyncingModelChanges, activeAgentOperations.isEmpty else {
            throw CancellationError()
        }
        errorMessage = nil
        await executeBridgeAction(command)
        try Task.checkCancellation()
        if errorMessage != nil { throw FleetBridgeBus.DeliveryError.rejected }
    }

    func executeBridgeAction(_ cmd: FleetBridgeActionCommand) async {
        switch cmd.action {
        case "open_gateway_window":
            onOpenMainWindowRequest?()
        case "sign_in":
            let email = (cmd.arguments["email"] ?? "").trimmingCharacters(in: .whitespacesAndNewlines)
            let password = cmd.arguments["password"] ?? ""
            let baseURL = (cmd.arguments["base_url"] ?? "").trimmingCharacters(in: .whitespacesAndNewlines)
            guard !email.isEmpty, !password.isEmpty else { return }
            errorMessage = nil
            statusBannerMessage = nil
            pending2FAToken = nil
            publishFleetGatewaySlot(forceBusy: true)
            await signIn(email: email, password: password, customBaseURL: baseURL.isEmpty ? nil : baseURL)
        case "verify_2fa":
            let code = (cmd.arguments["code"] ?? cmd.arguments["totp_code"] ?? "")
                .trimmingCharacters(in: .whitespacesAndNewlines)
            guard !code.isEmpty else { return }
            errorMessage = nil
            statusBannerMessage = nil
            publishFleetGatewaySlot(forceBusy: true)
            await verifyTwoFactor(code: code)
        case "cancel_sign_in":
            cancelPendingSignIn()
        case "reuse_opl_account":
            errorMessage = nil
            statusBannerMessage = nil
            pending2FAToken = nil
            publishFleetGatewaySlot(forceBusy: true)
            await reuseLocalOPLAccount(propagateToLink: cmd.arguments["from_peer"] != "true")
        case "provide_sso_token":
            await provideSSOTokenToLink()
        case "import_session":
            let access = cmd.arguments["access_token"] ?? ""
            let refresh = cmd.arguments["refresh_token"] ?? ""
            guard !refresh.isEmpty else { return }
            errorMessage = nil
            pending2FAToken = nil
            publishFleetGatewaySlot(forceBusy: true)
            await importPeerSession(accessToken: access, refreshToken: refresh)
        case "sign_out":
            errorMessage = nil
            pending2FAToken = nil
            await signOut()
        case "refresh_gateway":
            errorMessage = nil
            publishFleetGatewaySlot(forceBusy: true)
            await refreshGatewayAccountAndGroups()
        case "probe_models":
            errorMessage = nil
            publishFleetGatewaySlot(forceBusy: true)
            await probeAllGroupModels()
        case "sync_all_agents":
            errorMessage = nil
            publishFleetGatewaySlot(forceBusy: true)
            await applyAllInstalledAgents()
        case "sync_model_changes":
            errorMessage = nil
            publishFleetGatewaySlot(forceBusy: true)
            await syncPendingModelWhitelistChanges()
        case "set_agent_routing":
            guard let rawTarget = cmd.arguments["target"],
                  let target = AgentTargetID(rawValue: rawTarget) else { return }
            let enabled = cmd.arguments["enabled"] == "true"
            errorMessage = nil
            publishFleetGatewaySlot(forceBusy: true)
            setAgentGatewayEnabled(enabled, for: target)
            if enabled {
                await applyAgent(target)
            } else {
                await rollbackAgent(target)
            }
        default:
            break
        }
    }

    static func runHeadlessBridgeDrainOnce() async {
        KeychainSecretStore.disableUserInteractionForCurrentProcess()
        let store = GatewayCompanionStore(
            secretStore: FileBackedGatewaySecretStore.defaultStore(),
            listenForBridgeActions: false,
            includePlanDiffs: false
        )
        guard let bus = store.fleetBridgeBus else { return }
        _ = try? await bus.processActions(for: .gateway) { cmd in
            try await store.receiveBridgeAction(cmd)
        }
        store.publishFleetGatewaySlot()
    }

    func runBridgeHeartbeatTick() async {
        drainBridgeActionsIfNeeded()
        reloadLocalSnapshots(includePlanDiffs: false)
        publishFleetGatewaySlot()
    }

    static func runEmbeddedBridgeWorker() async {
        KeychainSecretStore.disableUserInteractionForCurrentProcess()
        let store = GatewayCompanionStore(
            secretStore: FileBackedGatewaySecretStore.defaultStore(),
            listenForBridgeActions: false,
            includePlanDiffs: false
        )
        guard let bus = store.fleetBridgeBus else { return }
        while !Task.isCancelled {
            _ = try? await bus.processActions(for: .gateway) { command in
                try await store.receiveBridgeAction(command)
            }
            store.state = store.metadataStore.load()
            store.isSignedIn = store.secretStore.hasSession()
            store.localOplReusable = OPLGatewayCoordinator.hasReusableLocalOPLSession(
                homeDirectory: store.effectiveHomeDirectory
            )
            store.publishFleetGatewaySlot()
            try? await Task.sleep(nanoseconds: 2_000_000_000)
        }
    }

    private func makeCoordinator() -> OPLGatewayCoordinator {
        OPLGatewayCoordinator(
            secretStore: secretStore,
            metadataStore: metadataStore,
            transport: transport,
            homeDirectory: effectiveHomeDirectory
        )
    }

    private func makeOrchestrator() -> AgentDistributionOrchestrator {
        let paths = environmentPathsOverride
            ?? AgentEnvironmentPaths.from(configurationURL: configurationURL)
        return AgentDistributionOrchestrator(
            environmentPaths: paths,
            secretStore: secretStore,
            metadataStore: metadataStore,
            transport: transport
        )
    }

    func reloadLocalSnapshots(includePlanDiffs: Bool? = nil) {
        state = metadataStore.load()
        isSignedIn = secretStore.hasSession()
        localOplReusable = OPLGatewayCoordinator.hasReusableLocalOPLSession(homeDirectory: effectiveHomeDirectory)
        let orchestrator = makeOrchestrator()
        let statuses = orchestrator.detectAll()
        installationStatuses = Dictionary(uniqueKeysWithValues: statuses.map { ($0.targetID, $0) })

        if includePlanDiffs ?? includePlanDiffsByDefault {
            let plans = orchestrator.plan()
            var nextPlans: [AgentTargetID: AgentPlanDiff] = [:]
            for (idx, result) in plans.enumerated() {
                let id = AgentTargetID.allCases[idx]
                if case .success(let diff) = result {
                    nextPlans[id] = diff
                }
            }
            planDiffs = nextPlans
        } else {
            planDiffs = [:]
        }
        publishFleetGatewaySlot()
    }

    func publishFleetGatewaySlot(forceBusy: Bool = false) {
        guard let bus = fleetBridgeBus else { return }
        let profile = state.account?.profile
        let usage = state.account?.usage
        let currency = profile?.balanceCurrency ?? usage?.currency ?? "USD"

        var quotas: [GatewayGroupQuotaItem] = []
        for (slug, meta) in state.managedGroupKeys.sorted(by: { $0.key < $1.key }) {
            let preserved = meta.preservedAttributes
            let unlimited = !GatewayManagedKey.hasPositiveQuotaLimit(in: preserved)
            let usedRaw = preserved?["used_quota"]?.doubleValue
                ?? preserved?["usedQuota"]?.doubleValue
                ?? preserved?["quota_used"]?.doubleValue
                ?? preserved?["quotaUsed"]?.doubleValue
            let explicitRemain = preserved?["remain_quota"]?.doubleValue
                ?? preserved?["remainQuota"]?.doubleValue
            let totalQuota = preserved?["quota"]?.doubleValue
                ?? preserved?["quota_limit"]?.doubleValue
                ?? preserved?["quotaLimit"]?.doubleValue
            let remainRaw: Double? = {
                if let explicitRemain {
                    return explicitRemain
                }
                if let totalQuota, totalQuota > 0 {
                    return max(0, totalQuota - (usedRaw ?? 0))
                }
                return nil
            }()
            let normalizeQuota: (Double?) -> Double? = { val in
                guard let val, val >= 0 else { return nil }
                return val > 10_000 ? (val / 500_000.0) : val
            }
            let descriptor = GatewayGroupCatalog.descriptor(forSlugOrLabel: slug)
            let availableLabel = state.availableGroups.first {
                $0.slug.lowercased() == slug.lowercased()
            }?.label.trimmingCharacters(in: .whitespacesAndNewlines)
            let groupDisplayName = (availableLabel?.isEmpty == false)
                ? availableLabel!
                : descriptor.keyLabel
            quotas.append(
                GatewayGroupQuotaItem(
                    groupSlug: slug,
                    displayName: groupDisplayName,
                    status: meta.status,
                    maskedKey: meta.maskedKey,
                    remainingQuotaUSD: unlimited ? nil : normalizeQuota(remainRaw),
                    usedQuotaUSD: normalizeQuota(usedRaw),
                    unlimited: unlimited
                )
            )
        }

        var routingModes: [String: String] = [:]
        for (target, status) in installationStatuses {
            routingModes[target.rawValue] = status.routingMode.rawValue
        }

        let mappedTargets: [GatewayAgentRoutingItem] = AgentTargetID.allCases.map { target in
            let inst = installationStatuses[target]
            let installed = inst?.installed ?? false
            let active = installed && inst?.routingMode == .gatewayActive
            let title = installed ? (inst?.routingMode.displayTitle ?? "官方/本地") : "未安装"
            return GatewayAgentRoutingItem(
                targetId: target.rawValue,
                displayName: target.displayName,
                installed: installed,
                gatewayActive: active,
                routingTitle: title
            )
        }

        let busy = forceBusy || isSigningIn || isRefreshingGateway || isProbingModels
            || isApplyingAllAgents || isSyncingModelChanges || !activeAgentOperations.isEmpty

        let payload = FleetGatewaySlotPayload(
            signedIn: isSignedIn || state.account != nil || !quotas.isEmpty,
            accountEmail: profile?.email,
            accountEmailMasked: FleetBridgeBus.maskEmail(profile?.email),
            localOplReusable: localOplReusable,
            pending2FA: pending2FAToken != nil,
            balanceAmount: profile?.balanceAmount,
            balanceCurrency: currency,
            todayCost: usage?.todayCost,
            todayTokens: usage?.todayTokens,
            groupQuotas: quotas,
            agentRoutingModes: routingModes,
            agentTargets: mappedTargets,
            pendingModelDiffCount: state.pendingModelChanges.count,
            isBusy: busy,
            statusMessage: statusBannerMessage,
            lastError: errorMessage,
            snapshotUpdatedAt: state.account?.updatedAt ?? Date()
        )

        let envelope = FleetBridgeSlotEnvelope(
            slotId: .gateway,
            canLead: false,
            appName: "OPL Gateway Companion",
            gateway: payload
        )
        try? bus.publishSlot(envelope)
    }

    private func propagateSSOToLinkIfNeeded() {
        guard let bus = fleetBridgeBus else { return }
        let linkSignedIn = bus.readActiveSlots()[.link]?.link?.accountSignedIn ?? false
        guard !linkSignedIn else { return }
        let accessToken = (try? secretStore.readSession())?.accessToken ?? ""
        var arguments: [String: String] = ["from_peer": "true"]
        if !accessToken.isEmpty {
            arguments["access_token"] = accessToken
        }
        try? bus.enqueueAction(
            FleetBridgeActionCommand(
                targetSlot: .link,
                action: "sync_from_gateway_vault",
                arguments: arguments
            )
        )
    }

    private func provideSSOTokenToLink() async {
        if isSignedIn {
            await refreshGatewayAccountAndGroups()
            propagateSSOToLinkIfNeeded()
        } else if localOplReusable {
            await reuseLocalOPLAccount(propagateToLink: true)
        }
    }

    func signIn(email: String, password: String, customBaseURL: String?) async {
        guard !isSigningIn else { return }
        isSigningIn = true
        defer { isSigningIn = false }
        let coordinator = makeCoordinator()
        do {
            let outcome = try await Task.detached(priority: .userInitiated) {
                try await coordinator.beginLogin(
                    email: email,
                    password: password,
                    controlBaseURL: customBaseURL,
                    claimAllGroups: true,
                    probeModelsAfterLogin: true
                )
            }.value
            switch outcome {
            case .twoFactorRequired(let tempToken):
                pending2FAToken = tempToken
                errorMessage = nil
                statusBannerMessage = "该账号启用了两步验证，请输入 6 位动态验证码。"
                publishFleetGatewaySlot()
            case .authenticated:
                pending2FAToken = nil
                reloadLocalSnapshots()
                statusBannerMessage = "已成功登录 OPL Cloud 并同步协议分组密钥、模型白名单与远控会话。"
                publishFleetGatewaySlot()
                propagateSSOToLinkIfNeeded()
            }
        } catch {
            reloadLocalSnapshots()
            errorMessage = GatewayRedaction.scrubText(error.localizedDescription)
            publishFleetGatewaySlot()
        }
    }

    func verifyTwoFactor(code: String) async {
        guard !isSigningIn else { return }
        guard let token = pending2FAToken, !token.isEmpty else {
            errorMessage = "两步验证挑战已过期，请重新登录。"
            publishFleetGatewaySlot()
            return
        }
        isSigningIn = true
        defer { isSigningIn = false }
        let coordinator = makeCoordinator()
        do {
            _ = try await Task.detached(priority: .userInitiated) {
                try await coordinator.verifyTwoFactorLogin(
                    tempToken: token,
                    totpCode: code,
                    claimAllGroups: true,
                    probeModelsAfterLogin: true
                )
            }.value
            pending2FAToken = nil
            reloadLocalSnapshots()
            statusBannerMessage = "已完成两步验证并同步 OPL Cloud 网关密钥与远控会话。"
            publishFleetGatewaySlot()
            propagateSSOToLinkIfNeeded()
        } catch {
            reloadLocalSnapshots()
            errorMessage = GatewayRedaction.scrubText(error.localizedDescription)
            publishFleetGatewaySlot()
        }
    }

    func cancelPendingSignIn() {
        pending2FAToken = nil
        errorMessage = nil
        statusBannerMessage = nil
        publishFleetGatewaySlot()
    }

    func reuseLocalOPLAccount(propagateToLink: Bool = true) async {
        guard !isSigningIn else { return }
        isSigningIn = true
        defer { isSigningIn = false }
        let coordinator = makeCoordinator()
        do {
            _ = try await Task.detached(priority: .userInitiated) {
                try await coordinator.reuseLocalOPLSession(
                    claimAllGroups: true,
                    probeModelsAfterLogin: true
                )
            }.value
            pending2FAToken = nil
            reloadLocalSnapshots()
            statusBannerMessage = "已复用本机 OPL Cloud 账号并自动同步分组密钥与模型白名单。"
            publishFleetGatewaySlot()
            if propagateToLink {
                propagateSSOToLinkIfNeeded()
            }
        } catch {
            reloadLocalSnapshots()
            errorMessage = GatewayRedaction.scrubText(error.localizedDescription)
            publishFleetGatewaySlot()
        }
    }

    func importPeerSession(accessToken: String, refreshToken: String) async {
        guard !isSigningIn, !isSignedIn else { return }
        isSigningIn = true
        defer { isSigningIn = false }
        let coordinator = makeCoordinator()
        do {
            _ = try await Task.detached(priority: .userInitiated) {
                try await coordinator.importSession(
                    accessToken: accessToken,
                    refreshToken: refreshToken,
                    claimAllGroups: true,
                    probeModelsAfterLogin: true
                )
            }.value
            pending2FAToken = nil
            reloadLocalSnapshots()
            statusBannerMessage = "已从 OPL Link 单点登录自动同步网关密钥与模型白名单。"
            publishFleetGatewaySlot()
        } catch {
            reloadLocalSnapshots()
            publishFleetGatewaySlot()
        }
    }

    func signOut() async {
        let coordinator = makeCoordinator()
        do {
            _ = try await Task.detached(priority: .userInitiated) {
                try await coordinator.logout(clearGroupKeysFromVault: false)
            }.value
            pending2FAToken = nil
            reloadLocalSnapshots()
            statusBannerMessage = "已退出 OPL Cloud 网关会话（本地已写入的 Agent 配置保持可用）。"
            publishFleetGatewaySlot()
        } catch {
            errorMessage = GatewayRedaction.scrubText(error.localizedDescription)
            publishFleetGatewaySlot()
        }
    }

    func refreshGatewayAccountAndGroups() async {
        guard !isRefreshingGateway else { return }
        isRefreshingGateway = true
        defer { isRefreshingGateway = false }
        let coordinator = makeCoordinator()
        do {
            _ = try await Task.detached(priority: .userInitiated) {
                try await coordinator.refreshAccountAndGroups()
            }.value
            reloadLocalSnapshots()
        } catch {
            reloadLocalSnapshots()
            errorMessage = GatewayRedaction.scrubText(error.localizedDescription)
            publishFleetGatewaySlot()
        }
    }

    func claimOrCreateKey(forGroupSlug slug: String, forceCreateNew: Bool = false) async {
        guard activeGroupOperation == nil else { return }
        activeGroupOperation = slug
        defer { activeGroupOperation = nil }
        let coordinator = makeCoordinator()
        do {
            let result = try await Task.detached(priority: .userInitiated) {
                let claimed = try await coordinator.claimOrCreateGroupKey(
                    groupSlug: slug,
                    adoptExistingInGroup: !forceCreateNew,
                    forceCreateNew: forceCreateNew
                )
                _ = await coordinator.probeGroupModels(groupSlug: slug, recordDiffBanner: true)
                return claimed
            }.value
            reloadLocalSnapshots()
            statusBannerMessage = "\(result.created ? "已新建" : "已认领")分组 \(slug) 密钥（\(result.metadata.maskedKey)）。"
            publishFleetGatewaySlot()
        } catch {
            reloadLocalSnapshots()
            errorMessage = GatewayRedaction.scrubText(error.localizedDescription)
            publishFleetGatewaySlot()
        }
    }

    func claimAllAuthorizedGroupKeys() async {
        guard activeGroupOperation == nil else { return }
        activeGroupOperation = "all"
        defer { activeGroupOperation = nil }
        let coordinator = makeCoordinator()
        do {
            _ = try await Task.detached(priority: .userInitiated) {
                _ = try await coordinator.claimOrCreateAllAuthorizedGroupKeys(adoptExistingInGroup: true)
                return await coordinator.probeAllConfiguredGroups(recordDiffBanner: true)
            }.value
            reloadLocalSnapshots()
            statusBannerMessage = "已同步全部授权分组密钥并刷新模型清单。"
            publishFleetGatewaySlot()
        } catch {
            reloadLocalSnapshots()
            errorMessage = GatewayRedaction.scrubText(error.localizedDescription)
            publishFleetGatewaySlot()
        }
    }

    func probeModels(forGroupSlug slug: String) async {
        guard !isProbingModels else { return }
        isProbingModels = true
        defer { isProbingModels = false }
        let coordinator = makeCoordinator()
        let outcome = await Task.detached(priority: .userInitiated) {
            await coordinator.probeGroupModels(groupSlug: slug, recordDiffBanner: true)
        }.value
        reloadLocalSnapshots()
        if let err = outcome.error, outcome.cache == nil {
            errorMessage = err
        } else if let diff = outcome.diff, diff.hasChanges {
            statusBannerMessage = "检测到模型列表更新：\(diff.summaryText)"
        }
        publishFleetGatewaySlot()
    }

    func probeAllGroupModels() async {
        guard !isProbingModels else { return }
        isProbingModels = true
        defer { isProbingModels = false }
        let coordinator = makeCoordinator()
        let outcome = await Task.detached(priority: .userInitiated) {
            await coordinator.probeAllConfiguredGroups(recordDiffBanner: true)
        }.value
        reloadLocalSnapshots()
        if !outcome.diffs.isEmpty {
            statusBannerMessage = "发现 \(outcome.diffs.count) 个分组模型列表变更，可一键同步至本机 Agent。"
        } else {
            statusBannerMessage = "已刷新全部已配置分组的真实可用模型。"
        }
        publishFleetGatewaySlot()
    }

    func setAgentGatewayEnabled(_ enabled: Bool, for target: AgentTargetID) {
        var latest = metadataStore.load()
        latest.setAgentEnabled(enabled, for: target)
        try? metadataStore.save(latest)
        reloadLocalSnapshots()
    }

    func openDiffPreview(for target: AgentTargetID) {
        let orchestrator = makeOrchestrator()
        let context = orchestrator.makeContext(groupSlugs: Set(target.requiredGroupSlugs))
        do {
            let diff = try orchestrator.adapter(for: target).planDiff(context: context)
            planDiffs[target] = diff
            previewingDiff = diff
        } catch {
            errorMessage = GatewayRedaction.scrubText(error.localizedDescription)
            publishFleetGatewaySlot()
        }
    }

    func applyAgent(_ target: AgentTargetID) async {
        guard !activeAgentOperations.contains(target) else { return }
        activeAgentOperations.insert(target)
        defer { activeAgentOperations.remove(target) }
        let orchestrator = makeOrchestrator()
        let results = await Task.detached(priority: .userInitiated) {
            orchestrator.apply(targets: [target], onlyInstalled: false)
        }.value
        reloadLocalSnapshots()
        if let first = results.first {
            if first.status == "failed" || first.status == "skipped_missing_key" {
                errorMessage = first.message
            } else {
                statusBannerMessage = first.message
            }
        }
        publishFleetGatewaySlot()
    }

    func applyAllInstalledAgents() async {
        guard !isApplyingAllAgents else { return }
        isApplyingAllAgents = true
        defer { isApplyingAllAgents = false }
        let orchestrator = makeOrchestrator()
        let results = await Task.detached(priority: .userInitiated) {
            orchestrator.apply(targets: AgentTargetID.allCases, onlyInstalled: true)
        }.value
        reloadLocalSnapshots()
        let appliedCount = results.filter { $0.status == "applied" || $0.status == "no_change" }.count
        let failed = results.filter { $0.status == "failed" }
        if !failed.isEmpty {
            errorMessage = failed.map { "\($0.targetID.displayName)：\($0.message)" }.joined(separator: "\n")
        } else {
            statusBannerMessage = "已完成 \(appliedCount) 个已安装 Agent 的网关配置同步。"
        }
        publishFleetGatewaySlot()
    }

    func rollbackAgent(_ target: AgentTargetID) async {
        guard !activeAgentOperations.contains(target) else { return }
        activeAgentOperations.insert(target)
        defer { activeAgentOperations.remove(target) }
        let orchestrator = makeOrchestrator()
        let results = await Task.detached(priority: .userInitiated) {
            orchestrator.rollback(targets: [target])
        }.value
        reloadLocalSnapshots()
        if let first = results.first {
            if first.status == "failed" {
                errorMessage = first.message
            } else {
                statusBannerMessage = first.message
            }
        }
        publishFleetGatewaySlot()
    }

    func verifyAgentConnectivity(_ target: AgentTargetID) async {
        guard !activeAgentOperations.contains(target) else { return }
        activeAgentOperations.insert(target)
        defer { activeAgentOperations.remove(target) }
        let orchestrator = makeOrchestrator()
        let reports = await Task.detached(priority: .userInitiated) {
            await orchestrator.doctor(targets: [target])
        }.value
        if let report = reports.first {
            connectivityReports[target] = report
        }
        reloadLocalSnapshots()
    }

    func verifyAllInstalledAgents() async {
        guard !isCheckingAllAgents else { return }
        isCheckingAllAgents = true
        defer { isCheckingAllAgents = false }
        let installedTargets = AgentTargetID.allCases.filter {
            installationStatuses[$0]?.installed == true
        }
        let targetsToCheck = installedTargets.isEmpty ? AgentTargetID.allCases : installedTargets
        let orchestrator = makeOrchestrator()
        let reports = await Task.detached(priority: .userInitiated) {
            await orchestrator.doctor(targets: targetsToCheck)
        }.value
        for rep in reports {
            connectivityReports[rep.targetID] = rep
        }
        reloadLocalSnapshots()
    }

    func syncPendingModelWhitelistChanges() async {
        guard !isSyncingModelChanges else { return }
        isSyncingModelChanges = true
        defer { isSyncingModelChanges = false }
        let orchestrator = makeOrchestrator()
        let results = await Task.detached(priority: .userInitiated) {
            orchestrator.syncAffectedAgentsForPendingModelChanges()
        }.value
        reloadLocalSnapshots()
        let failed = results.filter { $0.status == "failed" }
        if !failed.isEmpty {
            errorMessage = failed.map { "\($0.targetID.displayName)：\($0.message)" }.joined(separator: "\n")
        } else {
            statusBannerMessage = "已将最新分组模型白名单自动同步至受影响 Agent。"
        }
        publishFleetGatewaySlot()
    }

    func dismissPendingModelChanges() {
        let coordinator = makeCoordinator()
        try? coordinator.clearPendingModelChanges()
        reloadLocalSnapshots()
    }
}
