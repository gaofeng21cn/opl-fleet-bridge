import AppKit
import CodexModelCore
import OPLMacMenuBarKit
import SwiftUI

struct CompanionMenuBarView: View {
    @ObservedObject var store: CatalogStore
    @ObservedObject var gatewayStore: GatewayCompanionStore
    @ObservedObject var updater: AppUpdater
    let onOpenDestination: (SidebarDestination) -> Void

    @State private var isGatewayExpanded = true
    @State private var isAgentsExpanded = true

    var body: some View {
        VStack(spacing: 0) {
            OPLMenuBarHeader(
                title: "OPL Gateway Companion",
                subtitle: headerSubtitle,
                statusColor: gatewayStore.isSignedIn ? .green : .orange,
                icon: {
                    RoundedRectangle(cornerRadius: 8, style: .continuous)
                        .fill(.quaternary.opacity(0.65))
                        .frame(width: OPLMenuBarStyle.appIconSize, height: OPLMenuBarStyle.appIconSize)
                        .overlay {
                            Image(systemName: "network")
                                .font(.system(size: 15, weight: .semibold))
                                .foregroundStyle(Color.accentColor)
                        }
                        .accessibilityHidden(true)
                }
            ) {
                Button("打开主界面") {
                    onOpenDestination(.gateway)
                }
                .buttonStyle(.bordered)
                .controlSize(.small)
            }

            Divider()

            if gatewayStore.hasPendingModelChanges {
                ModelWhitelistBannerView(gatewayStore: gatewayStore, compact: true)
            }

            if let err = gatewayStore.errorMessage {
                OPLMenuBarErrorBanner(message: err, tint: .orange) {
                    gatewayStore.errorMessage = nil
                }
                Divider()
            }

            OPLMenuBarCollapsibleSection(
                title: "OPL Gateway",
                systemImage: "network",
                summary: "\(gatewayStore.state.managedGroupKeys.count) 组密钥就绪",
                statusColor: gatewayStore.isSignedIn ? .green : .secondary,
                isExpanded: $isGatewayExpanded
            ) {
                VStack(alignment: .leading, spacing: 8) {
                    HStack {
                        Text("账号")
                            .foregroundStyle(.secondary)
                        Spacer()
                        Text(gatewayStore.state.account?.profile.email ?? (gatewayStore.isSignedIn ? "已登录" : "未登录"))
                            .lineLimit(1)
                    }
                    .font(.caption)

                    if let balance = gatewayStore.state.account?.profile.balanceAmount {
                        let currency = gatewayStore.state.account?.profile.balanceCurrency ?? "USD"
                        let symbol = currency.uppercased() == "CNY" ? "¥" : "$"
                        HStack {
                            Text("余额")
                                .foregroundStyle(.secondary)
                            Spacer()
                            Text(String(format: "%@%.2f", symbol, balance))
                                .monospacedDigit()
                        }
                        .font(.caption)
                    }

                    HStack(spacing: 8) {
                        Button("刷新模型白名单") {
                            Task { await gatewayStore.probeAllGroupModels() }
                        }
                        .controlSize(.small)
                        .disabled(gatewayStore.isProbingModels || gatewayStore.state.managedGroupKeys.isEmpty)

                        Spacer()

                        Button("网关面板…") {
                            onOpenDestination(.gateway)
                        }
                        .buttonStyle(.link)
                        .font(.caption)
                    }
                }
            }

            Divider()

            OPLMenuBarCollapsibleSection(
                title: "本机 Agent 分发",
                systemImage: "bolt.horizontal.circle",
                summary: "\(gatewayStore.gatewayActiveAgentCount)/\(gatewayStore.installedAgentCount) 已启用",
                statusColor: gatewayStore.gatewayActiveAgentCount > 0 ? .green : .secondary,
                isExpanded: $isAgentsExpanded
            ) {
                VStack(alignment: .leading, spacing: 6) {
                    ForEach(AgentTargetID.allCases) { target in
                        let inst = gatewayStore.installationStatuses[target]
                        HStack(spacing: 6) {
                            Circle()
                                .fill(dotColor(for: inst))
                                .frame(width: 6, height: 6)
                            Text(target.displayName)
                                .font(.caption)
                            Spacer()
                            Text(inst?.installed == true ? inst!.routingMode.displayTitle : "未安装")
                                .font(.caption2)
                                .foregroundStyle(.secondary)
                        }
                    }

                    HStack(spacing: 8) {
                        Button("一键同步已安装 Agent") {
                            Task { await gatewayStore.applyAllInstalledAgents() }
                        }
                        .buttonStyle(.borderedProminent)
                        .controlSize(.small)
                        .disabled(gatewayStore.isApplyingAllAgents)

                        Spacer()

                        Button("分发详情…") {
                            onOpenDestination(.agents)
                        }
                        .buttonStyle(.link)
                        .font(.caption)
                    }
                    .padding(.top, 4)
                }
            }

            Divider()

            OPLMenuBarFooter(
                updater: updater,
                appName: "OPL Gateway Companion",
                onQuit: { NSApplication.shared.terminate(nil) }
            ) {
                HStack(spacing: 8) {
                    Button("Codex 目录") {
                        onOpenDestination(.codexAllModels)
                    }
                    .controlSize(.small)

                    Button("运行日志") {
                        onOpenDestination(.gatewayLogs)
                    }
                    .controlSize(.small)
                }
            } moreMenu: {
                Button("目录概览") {
                    onOpenDestination(.codexOverview)
                }
                Button("目录同步日志") {
                    onOpenDestination(.codexSyncLogs)
                }
                Divider()
                SettingsLink {
                    Text("设置…")
                }
            }
        }
        .oplMenuBarSurface()
    }

    private var headerSubtitle: String {
        if gatewayStore.isSignedIn {
            return "\(gatewayStore.state.account?.profile.email ?? "已连接网关") · \(gatewayStore.gatewayActiveAgentCount) 个 Agent 接入"
        }
        return "未登录网关 · \(store.snapshot.models.count) 个本地 Codex 模型"
    }

    private func dotColor(for status: AgentInstallationStatus?) -> Color {
        guard let status, status.installed else { return .secondary.opacity(0.4) }
        return status.routingMode == .gatewayActive ? .green : .orange
    }
}
