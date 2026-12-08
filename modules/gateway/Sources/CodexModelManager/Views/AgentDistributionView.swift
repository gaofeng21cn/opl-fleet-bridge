import CodexModelCore
import SwiftUI

struct AgentDistributionView: View {
    @ObservedObject var gatewayStore: GatewayCompanionStore

    var body: some View {
        Form {
            ForEach(AgentTargetID.allCases) { targetID in
                AgentTargetSectionView(
                    targetID: targetID,
                    gatewayStore: gatewayStore
                )
            }
        }
        .formStyle(.grouped)
        .navigationTitle("Agent 配置分发")
        .navigationSubtitle("写前自动备份 · 敏感文件强制 0600 权限 · 不覆盖各 Agent 官方订阅登录态")
        .toolbar {
            ToolbarItemGroup(placement: .primaryAction) {
                Button {
                    Task { await gatewayStore.verifyAllInstalledAgents() }
                } label: {
                    if gatewayStore.isCheckingAllAgents {
                        ProgressView().controlSize(.small)
                    } else {
                        Label("全部连通体检", systemImage: "stethoscope")
                    }
                }
                .help("对所有已安装的本机 Agent 执行连通体检")
                .disabled(gatewayStore.isCheckingAllAgents)

                Button {
                    Task { await gatewayStore.applyAllInstalledAgents() }
                } label: {
                    if gatewayStore.isApplyingAllAgents {
                        ProgressView().controlSize(.small)
                    } else {
                        Label("一键同步已安装 Agent", systemImage: "arrow.down.doc")
                    }
                }
                .buttonStyle(.borderedProminent)
                .help("备份并原子更新全部已安装 Agent 的网关配置")
                .disabled(gatewayStore.isApplyingAllAgents)
            }
        }
        .sheet(
            item: Binding(
                get: { gatewayStore.previewingDiff.map(IdentifiableDiffWrapper.init) },
                set: { if $0 == nil { gatewayStore.previewingDiff = nil } }
            )
        ) { wrapper in
            AgentDiffPreviewSheet(
                diff: wrapper.diff,
                onApply: {
                    let target = wrapper.diff.targetID
                    gatewayStore.previewingDiff = nil
                    Task { await gatewayStore.applyAgent(target) }
                },
                onClose: {
                    gatewayStore.previewingDiff = nil
                }
            )
        }
    }
}

private struct IdentifiableDiffWrapper: Identifiable {
    let diff: AgentPlanDiff
    var id: String { diff.targetID.rawValue }
}

private struct AgentTargetSectionView: View {
    let targetID: AgentTargetID
    @ObservedObject var gatewayStore: GatewayCompanionStore
    @State private var showDetails = false

    var body: some View {
        let status = gatewayStore.installationStatuses[targetID]
        let diff = gatewayStore.planDiffs[targetID]
        let pref = gatewayStore.state.agentPreferences[targetID.rawValue]
        let report = gatewayStore.connectivityReports[targetID]
        let isBusy = gatewayStore.activeAgentOperations.contains(targetID)
        let isEnabled = gatewayStore.state.isAgentEnabled(targetID)
        let models = diff?.modelWhitelist ?? gatewayStore.state.effectiveModels(forGroupSlug: targetID.requiredGroupSlug)
        let maskedKeyPreview = diff?.maskedKeyPreview
            ?? gatewayStore.state.managedGroupKeys[targetID.requiredGroupSlug]?.maskedKey
            ?? "未配置"
        let detectedPaths = status?.detectedPaths ?? []

        Section {
            Toggle(
                isOn: Binding(
                    get: { gatewayStore.state.isAgentEnabled(targetID) },
                    set: { gatewayStore.setAgentGatewayEnabled($0, for: targetID) }
                )
            ) {
                VStack(alignment: .leading, spacing: 3) {
                    HStack(spacing: 8) {
                        Label(targetID.displayName, systemImage: iconName(for: targetID))
                            .fontWeight(.medium)

                        if let status {
                            StatusBadge(
                                title: status.installed ? status.routingMode.displayTitle : "未检测到",
                                color: !status.installed ? .secondary : (status.routingMode == .gatewayActive ? .green : .orange)
                            )
                        }

                        if diff?.hasChanges == true {
                            StatusBadge(title: "待应用变更", color: Color.accentColor)
                        }
                    }

                    Text("协议分组：\(targetID.requiredGroupDisplayName) · 绑定密钥：\(maskedKeyPreview)")
                        .font(.caption.monospaced())
                        .foregroundStyle(.secondary)
                }
            }
            .toggleStyle(.switch)

            if let report {
                LabeledContent("连通体检") {
                    HStack(spacing: 8) {
                        Circle()
                            .fill(report.ok ? Color.green : Color.red)
                            .frame(width: 7, height: 7)
                        Text(report.message)
                            .foregroundStyle(report.ok ? Color.primary : Color.red)
                            .lineLimit(1)
                        if let acpOK = report.acpConvergenceVerified {
                            Text(acpOK ? "· ACP 已收敛" : "· ACP 异常")
                                .foregroundStyle(acpOK ? Color.secondary : Color.red)
                        }
                        Text("(\(report.latencyMs) ms)")
                            .monospacedDigit()
                            .foregroundStyle(.secondary)
                    }
                    .font(.caption)
                }
            } else if let summary = pref?.lastVerificationSummary, let ok = pref?.lastVerificationOK {
                LabeledContent("上次体检") {
                    HStack(spacing: 6) {
                        Circle()
                            .fill(ok ? Color.green : Color.orange)
                            .frame(width: 6, height: 6)
                        Text(summary)
                            .font(.caption)
                            .foregroundStyle(.secondary)
                            .lineLimit(1)
                    }
                }
            }

            if !models.isEmpty || !detectedPaths.isEmpty {
                DisclosureGroup(
                    isExpanded: $showDetails,
                    content: {
                        VStack(alignment: .leading, spacing: 6) {
                            if !models.isEmpty {
                                Text("分发模型：\(models.joined(separator: " · "))")
                                    .font(.caption.monospaced())
                                    .foregroundStyle(.secondary)
                                    .textSelection(.enabled)
                            }
                            if !detectedPaths.isEmpty {
                                Text("配置文件：\(detectedPaths.joined(separator: " · "))")
                                    .font(.caption2.monospaced())
                                    .foregroundStyle(.tertiary)
                                    .textSelection(.enabled)
                            }
                        }
                        .padding(.top, 4)
                        .frame(maxWidth: .infinity, alignment: .leading)
                    },
                    label: {
                        Text("模型白名单与检测路径（\(models.count) 个模型）")
                            .font(.caption)
                            .foregroundStyle(.secondary)
                    }
                )
            }

            HStack(spacing: 8) {
                Button("变更预览…") {
                    gatewayStore.openDiffPreview(for: targetID)
                }
                .controlSize(.small)

                Button("连通体检") {
                    Task { await gatewayStore.verifyAgentConnectivity(targetID) }
                }
                .controlSize(.small)
                .disabled(isBusy)

                Button("还原备份") {
                    Task { await gatewayStore.rollbackAgent(targetID) }
                }
                .controlSize(.small)
                .disabled(isBusy)

                Spacer()

                if let appliedAt = pref?.lastAppliedAt {
                    Text("上次应用：\(AppFormatters.timestamp.string(from: appliedAt))")
                        .font(.caption2)
                        .foregroundStyle(.tertiary)
                }

                Button {
                    Task { await gatewayStore.applyAgent(targetID) }
                } label: {
                    if isBusy {
                        ProgressView().controlSize(.small)
                    } else {
                        Text(isEnabled ? "应用网关配置" : "切回官方模式")
                    }
                }
                .buttonStyle(.borderedProminent)
                .controlSize(.small)
                .disabled(isBusy)
            }
        }
    }

    private func iconName(for id: AgentTargetID) -> String {
        switch id {
        case .codex: return "terminal"
        case .claudeCode: return "sparkles.rectangle.stack"
        case .deepSeekHarness: return "cpu"
        case .crommaCode: return "point.3.connected.trianglepath.dotted"
        case .agy: return "bolt.shield"
        }
    }
}

private struct AgentDiffPreviewSheet: View {
    let diff: AgentPlanDiff
    let onApply: () -> Void
    let onClose: () -> Void

    var body: some View {
        VStack(spacing: 0) {
            HStack {
                VStack(alignment: .leading, spacing: 3) {
                    Text("\(diff.targetName) · 脱敏变更预览")
                        .font(.title3.weight(.semibold))
                    Text("目标模式：\(diff.desiredEnabled ? "启用 OPL Gateway" : "暂停切回官方订阅") · 分组密钥：\(diff.maskedKeyPreview)")
                        .font(.caption.monospaced())
                        .foregroundStyle(.secondary)
                }
                Spacer()
                StatusBadge(
                    title: diff.hasChanges ? "有待写入变更" : "与磁盘一致",
                    color: diff.hasChanges ? Color.accentColor : .green
                )
            }
            .padding(20)

            Divider()

            if diff.files.isEmpty && diff.notes.isEmpty {
                ContentUnavailableView("当前无可预览的文件写入项", systemImage: "doc.questionmark")
                    .frame(maxWidth: .infinity, maxHeight: .infinity)
            } else {
                Form {
                    if !diff.files.isEmpty {
                        Section("目标文件计划") {
                            ForEach(diff.files) { file in
                                VStack(alignment: .leading, spacing: 4) {
                                    HStack {
                                        StatusBadge(
                                            title: actionLabel(file.action),
                                            color: actionColor(file.action)
                                        )
                                        Spacer()
                                        Text("权限 \(file.permissionsOctal)")
                                            .font(.caption.monospaced())
                                            .foregroundStyle(.tertiary)
                                    }
                                    Text(file.path)
                                        .font(.caption.monospaced())
                                        .textSelection(.enabled)
                                    Text(file.summary)
                                        .font(.caption)
                                        .foregroundStyle(.secondary)
                                }
                                .padding(.vertical, 2)
                            }
                        }
                    }

                    if !diff.notes.isEmpty {
                        Section("安全与防覆盖保护") {
                            ForEach(diff.notes, id: \.self) { note in
                                Label(note, systemImage: "checkmark.shield")
                                    .font(.callout)
                                    .foregroundStyle(.secondary)
                            }
                        }
                    }
                }
                .formStyle(.grouped)
            }

            Divider()

            HStack {
                Button("取消", role: .cancel, action: onClose)
                    .keyboardShortcut(.cancelAction)
                Spacer()
                Button("备份并原子应用", action: onApply)
                    .buttonStyle(.borderedProminent)
                    .keyboardShortcut(.defaultAction)
            }
            .padding(16)
        }
        .frame(width: 660, height: 480)
    }

    private func actionLabel(_ raw: String) -> String {
        switch raw {
        case "create": return "新建文件"
        case "update": return "原子更新"
        default: return "保持不变"
        }
    }

    private func actionColor(_ raw: String) -> Color {
        switch raw {
        case "create": return .green
        case "update": return Color.accentColor
        default: return .secondary
        }
    }
}
