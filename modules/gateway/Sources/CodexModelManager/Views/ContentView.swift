import BridgePanels
import SwiftUI

struct ContentView: View {
    @ObservedObject var store: CatalogStore
    @ObservedObject var gatewayStore: GatewayCompanionStore
    @ObservedObject var updater: AppUpdater
    @Binding var selectedRawValue: String

    private var activeDestination: SidebarDestination {
        SidebarDestination.resolve(selectedRawValue)
    }

    private var selection: Binding<SidebarDestination?> {
        Binding(
            get: { activeDestination },
            set: { selectedRawValue = ($0 ?? .gateway).rawValue }
        )
    }

    private var combinedErrorBinding: Binding<Bool> {
        Binding(
            get: { store.errorMessage != nil || gatewayStore.errorMessage != nil },
            set: {
                if !$0 {
                    store.errorMessage = nil
                    gatewayStore.errorMessage = nil
                }
            }
        )
    }

    var body: some View {
        NavigationSplitView {
            SidebarView(
                selection: selection,
                store: store,
                gatewayStore: gatewayStore,
                updater: updater
            )
            .navigationSplitViewColumnWidth(min: 205, ideal: 225, max: 270)
        } detail: {
            VStack(spacing: 0) {
                ModelWhitelistBannerView(gatewayStore: gatewayStore)

                if let banner = gatewayStore.statusBannerMessage {
                    HStack(spacing: 8) {
                        Circle()
                            .fill(Color.green)
                            .frame(width: 7, height: 7)
                        Text(banner)
                            .font(.caption)
                            .foregroundStyle(.primary)
                        Spacer()
                        Button {
                            gatewayStore.statusBannerMessage = nil
                        } label: {
                            Image(systemName: "xmark")
                                .font(.caption2)
                        }
                        .buttonStyle(.plain)
                        .foregroundStyle(.secondary)
                    }
                    .padding(.horizontal, 16)
                    .padding(.vertical, 8)
                    .background(.bar)
                    .overlay(alignment: .bottom) { Divider() }
                }

                detailView
                    .frame(maxWidth: .infinity, maxHeight: .infinity)
            }
        }
        .navigationSplitViewStyle(.balanced)
        .task {
            gatewayStore.reloadLocalSnapshots()
            if store.isConfigured {
                await store.refresh()
            }
        }
        .sheet(isPresented: $store.isPresentingAddModel) {
            AddModelView(
                store: store,
                templates: store.snapshot.models
            )
        }
        .alert("操作未完成", isPresented: combinedErrorBinding) {
            Button("好", role: .cancel) {
                store.errorMessage = nil
                gatewayStore.errorMessage = nil
            }
        } message: {
            Text(gatewayStore.errorMessage ?? store.errorMessage ?? "")
        }
    }

    @ViewBuilder
    private var detailView: some View {
        switch activeDestination {
        case .gateway:
            GatewaySectionView(gatewayStore: gatewayStore)
        case .agents:
            AgentDistributionView(gatewayStore: gatewayStore)
        case .codexOverview:
            if store.isConfigured {
                OverviewView(store: store)
            } else {
                SetupView(store: store)
            }
        case .codexAllModels:
            if store.isConfigured {
                ModelListView(
                    store: store,
                    title: "全部模型",
                    subtitle: "OpenAI 官方目录与本机自定义模型的合并结果（共 \(store.snapshot.models.count) 个）",
                    models: store.snapshot.models
                )
            } else {
                SetupView(store: store)
            }
        case .codexCustomModels:
            if store.isConfigured {
                ModelListView(
                    store: store,
                    title: "自定义模型",
                    subtitle: "由本机权威自定义源维护，优先级位于官方模型之后",
                    models: store.snapshot.customModels,
                    addAction: { store.isPresentingAddModel = true }
                )
            } else {
                SetupView(store: store)
            }
        case .gatewayLogs:
            GatewayDiagnosticLogsView(
                entries: gatewayStore.state.diagnosticLogs,
                onRefresh: { gatewayStore.reloadLocalSnapshots() }
            )
        case .codexSyncLogs:
            SyncLogView(
                records: store.snapshot.records,
                isSyncing: store.isSyncing,
                isConfigured: store.isConfigured,
                onSyncNow: { Task { await store.syncNow() } }
            )
        }
    }
}
