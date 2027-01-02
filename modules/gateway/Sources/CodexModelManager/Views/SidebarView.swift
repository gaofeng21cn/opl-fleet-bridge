import OPLMacMenuBarKit
import BridgePanels
import SwiftUI

struct SidebarView: View {
    @Binding var selection: SidebarDestination?
    @ObservedObject var store: CatalogStore
    @ObservedObject var gatewayStore: GatewayCompanionStore
    @ObservedObject var updater: AppUpdater

    var body: some View {
        List(selection: $selection) {
            Section("控制面") {
                ForEach(SidebarDestination.controlPlaneItems) { destination in
                    sidebarRow(for: destination)
                }
            }

            Section("Codex 模型目录") {
                ForEach(SidebarDestination.codexCatalogItems) { destination in
                    sidebarRow(for: destination)
                }
            }

            Section("诊断与记录") {
                ForEach(SidebarDestination.diagnosticItems) { destination in
                    sidebarRow(for: destination)
                }
            }
        }
        .listStyle(.sidebar)
        .modifier(SidebarBottomBarModifier(gatewayStore: gatewayStore, updater: updater))
        .navigationTitle("OPL Gateway Companion")
    }

    @ViewBuilder
    private func sidebarRow(for destination: SidebarDestination) -> some View {
        HStack(spacing: 6) {
            Label(destination.title, systemImage: destination.icon)
                .lineLimit(1)
                .truncationMode(.tail)

            Spacer(minLength: 4)

            switch destination {
            case .gateway:
                if gatewayStore.hasPendingModelChanges {
                    Circle()
                        .fill(Color.accentColor)
                        .frame(width: 7, height: 7)
                }
            case .agents:
                Text("\(gatewayStore.gatewayActiveAgentCount)/\(gatewayStore.installedAgentCount)")
                    .font(.caption2.monospacedDigit())
                    .foregroundStyle(.secondary)
            case .codexAllModels:
                if store.isConfigured {
                    Text("\(store.snapshot.models.count)")
                        .font(.caption2.monospacedDigit())
                        .foregroundStyle(.secondary)
                }
            case .codexCustomModels:
                if store.isConfigured, !store.snapshot.customModels.isEmpty {
                    Text("\(store.snapshot.customModels.count)")
                        .font(.caption2.monospacedDigit())
                        .foregroundStyle(.secondary)
                }
            case .codexOverview, .gatewayLogs, .codexSyncLogs:
                EmptyView()
            }
        }
        .tag(destination)
    }
}

private struct SidebarBottomBarModifier: ViewModifier {
    @ObservedObject var gatewayStore: GatewayCompanionStore
    @ObservedObject var updater: AppUpdater

    private var footerContent: some View {
        VStack(alignment: .leading, spacing: 8) {
            OPLMenuBarUpdateBanner(updater: updater)

            HStack(spacing: 6) {
                Circle()
                    .fill(gatewayStore.isSignedIn ? Color.green : Color.secondary)
                    .frame(width: 6, height: 6)
                Text(gatewayStore.isSignedIn ? "网关已连接" : "网关未登录")
                    .font(.caption)
                    .foregroundStyle(.secondary)
                    .lineLimit(1)

                Spacer(minLength: 4)

                SettingsLink {
                    Image(systemName: "gearshape")
                        .font(.caption)
                }
                .buttonStyle(.borderless)
                .foregroundStyle(.secondary)
                .help("打开设置（⌘,）")
            }

            Text(updater.currentVersionLabel)
                .font(.caption2)
                .monospacedDigit()
                .foregroundStyle(.tertiary)
        }
        .frame(maxWidth: .infinity, alignment: .leading)
        .padding(.horizontal, 12)
        .padding(.vertical, 8)
    }

    @ViewBuilder
    func body(content: Content) -> some View {
        #if compiler(>=6.2)
        if #available(macOS 26.0, *) {
            content.safeAreaBar(edge: .bottom, alignment: .leading, spacing: 0) {
                footerContent
            }
        } else {
            legacyFooter(for: content)
        }
        #else
        legacyFooter(for: content)
        #endif
    }

    @ViewBuilder
    private func legacyFooter(for content: Content) -> some View {
        content.safeAreaInset(edge: .bottom, spacing: 0) {
            footerContent
                .background(.bar)
                .overlay(alignment: .top) { Divider() }
        }
    }
}
