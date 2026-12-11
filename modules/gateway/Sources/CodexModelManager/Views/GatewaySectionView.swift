import CodexModelCore
import SwiftUI

struct GatewaySectionView: View {
    @ObservedObject var gatewayStore: GatewayCompanionStore
    @State private var emailInput: String = ""
    @State private var passwordInput: String = ""
    @State private var totpCodeInput: String = ""
    @State private var customBaseURL: String = ""
    @State private var showEndpointOverride = false

    var body: some View {
        Form {
            if gatewayStore.isSignedIn || gatewayStore.state.account != nil {
                accountSection
                usageSection
            } else {
                loginSection
            }

            protocolGroupsSection
        }
        .formStyle(.grouped)
        .navigationTitle("OPL Gateway")
        .navigationSubtitle(subtitleText)
        .toolbar {
            ToolbarItemGroup(placement: .primaryAction) {
                Button {
                    gatewayStore.reloadLocalSnapshots()
                    if gatewayStore.isSignedIn {
                        Task { await gatewayStore.refreshGatewayAccountAndGroups() }
                    }
                } label: {
                    if gatewayStore.isRefreshingGateway {
                        ProgressView().controlSize(.small)
                    } else {
                        Label("刷新账户", systemImage: "arrow.clockwise")
                    }
                }
                .help("刷新网关账户与分组状态")
                .disabled(gatewayStore.isRefreshingGateway)

                Button {
                    Task { await gatewayStore.probeAllGroupModels() }
                } label: {
                    if gatewayStore.isProbingModels {
                        ProgressView().controlSize(.small)
                    } else {
                        Label("探测模型白名单", systemImage: "sparkles")
                    }
                }
                .help("向全部已托管密钥的分组端点实时探测可用模型")
                .disabled(gatewayStore.isProbingModels || gatewayStore.state.managedGroupKeys.isEmpty)
            }
        }
        .onAppear {
            if emailInput.isEmpty, let existing = gatewayStore.state.account?.profile.email {
                emailInput = existing
            }
            if customBaseURL.isEmpty {
                customBaseURL = gatewayStore.state.controlBaseURL
            }
        }
    }

    private var subtitleText: String {
        if gatewayStore.isSignedIn {
            let email = gatewayStore.state.account?.profile.email ?? "会话已连接"
            return "\(email) · 已托管 \(gatewayStore.state.managedGroupKeys.count)/\(displayedGroupSlugs.count) 组密钥"
        }
        return "托管多协议分组密钥并实时探测上游可用模型白名单"
    }

    private var loginSection: some View {
        Section {
            if gatewayStore.localOplReusable && gatewayStore.pending2FAToken == nil {
                HStack {
                    VStack(alignment: .leading, spacing: 2) {
                        Text("检测到本机已登录 One Person Lab")
                            .fontWeight(.medium)
                        Text("可一键复用本机 OPL Cloud 会话并同步网关密钥与 OPL Link 远控")
                            .font(.caption)
                            .foregroundStyle(.secondary)
                    }
                    Spacer()
                    Button {
                        Task { await gatewayStore.reuseLocalOPLAccount() }
                    } label: {
                        if gatewayStore.isSigningIn {
                            ProgressView().controlSize(.small)
                        } else {
                            Text("复用本机 OPL Cloud 账号")
                        }
                    }
                    .buttonStyle(.borderedProminent)
                    .disabled(gatewayStore.isSigningIn)
                }
            }

            if gatewayStore.pending2FAToken != nil {
                TextField("6 位两步验证码", text: $totpCodeInput, prompt: Text("123456"))
                    .onSubmit { submitTwoFactor() }

                HStack {
                    Button("返回重新登录") {
                        totpCodeInput = ""
                        gatewayStore.cancelPendingSignIn()
                    }
                    Spacer()
                    Button {
                        submitTwoFactor()
                    } label: {
                        if gatewayStore.isSigningIn {
                            ProgressView().controlSize(.small)
                        } else {
                            Text("验证并登录")
                        }
                    }
                    .buttonStyle(.borderedProminent)
                    .disabled(
                        gatewayStore.isSigningIn
                            || totpCodeInput.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
                    )
                }
            } else {
                TextField("OPL Cloud 账号邮箱", text: $emailInput, prompt: Text("name@example.com"))
                    .textContentType(.username)

                SecureField("登录密码", text: $passwordInput, prompt: Text("仅换取会话令牌，不保存明文密码"))
                    .textContentType(.password)
                    .onSubmit { submitLogin() }

                DisclosureGroup("控制面端点", isExpanded: $showEndpointOverride) {
                    LabeledContent("服务地址") {
                        HStack(spacing: 8) {
                            TextField(OPLGatewayControlClient.defaultControlBaseURL, text: $customBaseURL)
                                .multilineTextAlignment(.trailing)
                                .font(.caption.monospaced())
                            Button("恢复默认") {
                                customBaseURL = OPLGatewayControlClient.defaultControlBaseURL
                            }
                            .controlSize(.small)
                        }
                    }
                }

                HStack {
                    Text("本机标识：\(gatewayStore.state.hostIdentifier)")
                        .font(.caption.monospaced())
                        .foregroundStyle(.secondary)
                        .textSelection(.enabled)

                    Spacer()

                    Button {
                        submitLogin()
                    } label: {
                        if gatewayStore.isSigningIn {
                            ProgressView().controlSize(.small)
                        } else {
                            Text("登录 OPL Cloud 并认领密钥")
                        }
                    }
                    .buttonStyle(.borderedProminent)
                    .disabled(
                        gatewayStore.isSigningIn
                            || emailInput.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
                            || passwordInput.isEmpty
                    )
                }
            }
        } header: {
            Text("OPL Cloud 账号登录（网关与远控单点互通）")
        } footer: {
            Text("会话令牌与各协议分组 sk-* 密钥均安全保存在本机 0600 凭据保险库中。")
        }
    }

    private var accountSection: some View {
        Section("账户状态") {
            HStack(spacing: 12) {
                Image(systemName: "person.crop.circle.fill")
                    .font(.title2)
                    .foregroundStyle(.secondary)

                VStack(alignment: .leading, spacing: 2) {
                    Text(gatewayStore.state.account?.profile.displayName
                         ?? gatewayStore.state.account?.profile.email
                         ?? "已登录账户")
                        .font(.headline)
                    Text(gatewayStore.state.account?.profile.email ?? gatewayStore.state.controlBaseURL)
                        .font(.caption)
                        .foregroundStyle(.secondary)
                }

                Spacer()

                if let status = gatewayStore.state.account?.profile.status {
                    StatusBadge(
                        title: status == "active" ? "正常" : status,
                        color: status == "active" ? .green : .orange
                    )
                }

                Button("注销", role: .destructive) {
                    passwordInput = ""
                    Task { await gatewayStore.signOut() }
                }
                .controlSize(.small)
            }

            LabeledContent("本机标识") {
                Text(gatewayStore.state.hostIdentifier)
                    .font(.caption.monospaced())
                    .foregroundStyle(.secondary)
                    .textSelection(.enabled)
            }

            LabeledContent("推理端点") {
                Text(gatewayStore.state.inferenceOrigin)
                    .font(.caption.monospaced())
                    .foregroundStyle(.secondary)
                    .textSelection(.enabled)
            }
        }
    }

    private var usageSection: some View {
        Section("余额与用量") {
            LabeledContent("账户余额") {
                Text(
                    formattedCurrency(
                        gatewayStore.state.account?.profile.balanceAmount,
                        currency: gatewayStore.state.account?.profile.balanceCurrency ?? "USD"
                    )
                )
                .monospacedDigit()
            }

            LabeledContent("今日消耗") {
                Text(
                    formattedUsagePair(
                        tokens: gatewayStore.state.account?.usage?.todayTokens,
                        cost: gatewayStore.state.account?.usage?.todayCost,
                        currency: gatewayStore.state.account?.usage?.currency ?? "USD"
                    )
                )
                .monospacedDigit()
                .foregroundStyle(.secondary)
            }

            LabeledContent("累计消耗") {
                Text(
                    formattedUsagePair(
                        tokens: gatewayStore.state.account?.usage?.totalTokens,
                        cost: gatewayStore.state.account?.usage?.totalCost,
                        currency: gatewayStore.state.account?.usage?.currency ?? "USD"
                    )
                )
                .monospacedDigit()
                .foregroundStyle(.secondary)
            }

            LabeledContent("已托管分组密钥") {
                HStack(spacing: 10) {
                    Text("\(gatewayStore.state.managedGroupKeys.count) / \(displayedGroupSlugs.count)")
                        .monospacedDigit()
                        .foregroundStyle(.secondary)

                    if gatewayStore.isSignedIn {
                        Button("一键认领全部分组 Key") {
                            Task { await gatewayStore.claimAllAuthorizedGroupKeys() }
                        }
                        .controlSize(.small)
                        .disabled(gatewayStore.activeGroupOperation != nil)
                    }
                }
            }
        }
    }

    private var protocolGroupsSection: some View {
        Section {
            ForEach(displayedGroupSlugs, id: \.self) { slug in
                GatewayGroupRowView(
                    slug: slug,
                    gatewayStore: gatewayStore
                )
            }
        } header: {
            Text("协议分组与模型白名单")
        } footer: {
            Text("按协议分组签发独立本机密钥，直接向分组端点探测当前开放的模型列表。")
        }
    }

    private var displayedGroupSlugs: [String] {
        var slugs = GatewayGroupCatalog.knownGroups.map(\.slug)
        for group in gatewayStore.state.availableGroups where !slugs.contains(group.slug) {
            slugs.append(group.slug)
        }
        return slugs
    }

    private func submitLogin() {
        let email = emailInput.trimmingCharacters(in: .whitespacesAndNewlines)
        let pwd = passwordInput
        let endpoint = customBaseURL.trimmingCharacters(in: .whitespacesAndNewlines)
        passwordInput = ""
        Task {
            await gatewayStore.signIn(
                email: email,
                password: pwd,
                customBaseURL: endpoint.isEmpty ? nil : endpoint
            )
        }
    }

    private func submitTwoFactor() {
        let code = totpCodeInput.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !code.isEmpty else { return }
        totpCodeInput = ""
        Task {
            await gatewayStore.verifyTwoFactor(code: code)
        }
    }

    private func formattedCurrency(_ amount: Double?, currency: String) -> String {
        guard let amount else { return "—" }
        let symbol = currency.uppercased() == "CNY" ? "¥" : "$"
        return String(format: "%@%.2f", symbol, amount)
    }

    private func formattedUsagePair(tokens: Int64?, cost: Double?, currency: String) -> String {
        let tokenPart: String
        if let tokens {
            if tokens >= 1_000_000 {
                tokenPart = String(format: "%.1fM tok", Double(tokens) / 1_000_000.0)
            } else if tokens >= 1_000 {
                tokenPart = String(format: "%.1fK tok", Double(tokens) / 1_000.0)
            } else {
                tokenPart = "\(tokens) tok"
            }
        } else {
            tokenPart = "—"
        }
        if let cost {
            let symbol = currency.uppercased() == "CNY" ? "¥" : "$"
            return "\(tokenPart) · \(String(format: "%@%.2f", symbol, cost))"
        }
        return tokenPart
    }
}

private struct GatewayGroupRowView: View {
    let slug: String
    @ObservedObject var gatewayStore: GatewayCompanionStore
    @State private var isShowingModels = false

    var body: some View {
        let descriptor = GatewayGroupCatalog.descriptor(forSlugOrLabel: slug)
        let available = gatewayStore.state.availableGroups.first(where: { $0.slug == slug })
        let keyMeta = gatewayStore.state.managedGroupKeys[slug]
        let cache = gatewayStore.state.modelCache[slug]
        let models = gatewayStore.state.effectiveModels(forGroupSlug: slug)

        VStack(alignment: .leading, spacing: 6) {
            HStack(alignment: .center, spacing: 10) {
                VStack(alignment: .leading, spacing: 2) {
                    HStack(spacing: 8) {
                        Text(available?.label ?? descriptor.displayName)
                            .fontWeight(.medium)

                        Text(descriptor.discoveryKind == .geminiNative ? "GET /v1beta/models" : "GET /v1/models")
                            .font(.caption2.monospaced())
                            .foregroundStyle(.tertiary)

                        if let rate = available?.rateMultiplier {
                            Text(String(format: "· %.2fx", rate))
                                .font(.caption2.monospacedDigit())
                                .foregroundStyle(.tertiary)
                        }
                    }

                    HStack(spacing: 10) {
                        Text("密钥：\(keyMeta?.maskedKey ?? "未配置")")
                            .font(.caption.monospaced())
                            .foregroundStyle(.secondary)
                        if let probedAt = cache?.probedAt {
                            Text("探测于 \(AppFormatters.timestamp.string(from: probedAt))")
                                .font(.caption)
                                .foregroundStyle(.tertiary)
                        }
                    }
                }

                Spacer()

                if keyMeta != nil {
                    StatusBadge(title: "已托管", color: .green)
                } else if available != nil {
                    StatusBadge(title: "待认领", color: .orange)
                } else {
                    StatusBadge(title: "未授权", color: .secondary)
                }

                if gatewayStore.isSignedIn {
                    Menu {
                        Button("认领已有或创建本机分组 Key") {
                            Task { await gatewayStore.claimOrCreateKey(forGroupSlug: slug, forceCreateNew: false) }
                        }
                        Button("强制新建独立本机分组 Key") {
                            Task { await gatewayStore.claimOrCreateKey(forGroupSlug: slug, forceCreateNew: true) }
                        }
                    } label: {
                        Text(keyMeta == nil ? "认领 Key" : "管理 Key")
                    }
                    .controlSize(.small)
                    .fixedSize()
                    .disabled(gatewayStore.activeGroupOperation != nil)
                }

                Button {
                    Task { await gatewayStore.probeModels(forGroupSlug: slug) }
                } label: {
                    Image(systemName: "arrow.clockwise")
                }
                .controlSize(.small)
                .help("刷新该分组可用模型白名单")
                .disabled(keyMeta == nil || gatewayStore.isProbingModels)
            }

            if !models.isEmpty {
                DisclosureGroup(
                    isExpanded: $isShowingModels,
                    content: {
                        Text(models.joined(separator: "  ·  "))
                            .font(.caption.monospaced())
                            .foregroundStyle(.secondary)
                            .textSelection(.enabled)
                            .padding(.top, 4)
                            .frame(maxWidth: .infinity, alignment: .leading)
                    },
                    label: {
                        Text("\(models.count) 个可用模型（\(cache != nil ? "实时探测" : "默认白名单")）")
                            .font(.caption)
                            .foregroundStyle(.secondary)
                    }
                )
            }

            if let lastError = cache?.lastError {
                Text("使用离线缓存：\(lastError)")
                    .font(.caption2)
                    .foregroundStyle(.orange)
            }
        }
        .padding(.vertical, 2)
    }
}
