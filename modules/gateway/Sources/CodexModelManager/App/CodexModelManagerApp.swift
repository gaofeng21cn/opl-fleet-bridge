import AppKit
import OPLMacMenuBarKit
import BridgePanels
import SwiftUI

final class AppDelegate: NSObject, NSApplicationDelegate {
    func applicationDidFinishLaunching(_ notification: Notification) {
        NSApp.setActivationPolicy(.regular)
        NSApp.activate(ignoringOtherApps: true)
    }
}

@main
enum CodexModelManagerEntry {
    @MainActor
    static func main() async {
        if CommandLine.arguments.contains("--drain-bridge-once") {
            await GatewayCompanionStore.runHeadlessBridgeDrainOnce()
            return
        }
        if CommandLine.arguments.contains("--bridge-worker") {
            await GatewayCompanionStore.runEmbeddedBridgeWorker()
            return
        }
        CodexModelManagerApp.main()
    }
}

struct CodexModelManagerApp: App {
    @NSApplicationDelegateAdaptor(AppDelegate.self) private var appDelegate
    @Environment(\.openWindow) private var openWindow
    @StateObject private var store = CatalogStore()
    @StateObject private var gatewayStore = GatewayCompanionStore(listenForBridgeActions: !EmbeddedLifecycle.enabled)
    @StateObject private var updater = AppUpdater()
    @AppStorage("selectedDestination") private var selectedRawValue = SidebarDestination.gateway.rawValue
    @AppStorage("showStandaloneGatewayMenuBar") private var showStandaloneMenuBar = false

    var body: some Scene {
        WindowGroup("OPL Gateway Companion", id: "main-window") {
            ContentView(
                store: store,
                gatewayStore: gatewayStore,
                updater: updater,
                selectedRawValue: $selectedRawValue
            )
            .frame(minWidth: 960, minHeight: 620)
            .onAppear {
                gatewayStore.onOpenMainWindowRequest = {
                    selectedRawValue = SidebarDestination.gateway.rawValue
                    openWindow(id: "main-window")
                    NSApp.activate(ignoringOtherApps: true)
                }
            }
        }
        .defaultSize(width: 1_160, height: 740)
        .windowToolbarStyle(.unified)
        .commands {
            CommandGroup(after: .appInfo) {
                if !EmbeddedLifecycle.enabled {
                Button("检查更新…") {
                    updater.checkForUpdates()
                }
                .disabled(!updater.canCheckForUpdates)
                }
            }

            CommandMenu("网关与模型") {
                Button("刷新状态") {
                    gatewayStore.reloadLocalSnapshots()
                    Task { await store.refresh() }
                }
                .keyboardShortcut("r")

                Button("探测分组模型白名单") {
                    Task { await gatewayStore.probeAllGroupModels() }
                }
                .keyboardShortcut("m", modifiers: [.command, .shift])
                .disabled(gatewayStore.isProbingModels || gatewayStore.state.managedGroupKeys.isEmpty)

                Button("一键同步全部已安装 Agent") {
                    Task { await gatewayStore.applyAllInstalledAgents() }
                }
                .keyboardShortcut("a", modifiers: [.command, .shift])
                .disabled(gatewayStore.isApplyingAllAgents)

                Divider()

                Button("立即同步 Codex 目录") {
                    Task { await store.syncNow() }
                }
                .keyboardShortcut("r", modifiers: [.command, .shift])
                .disabled(store.isSyncing || !store.isConfigured)

                Button("新增自定义模型…") {
                    selectedRawValue = SidebarDestination.codexCustomModels.rawValue
                    store.isPresentingAddModel = true
                }
                .keyboardShortcut("n")
                .disabled(!store.isConfigured)
            }
        }

        MenuBarExtra(isInserted: EmbeddedLifecycle.enabled ? .constant(false) : $showStandaloneMenuBar) {
            CompanionMenuBarView(
                store: store,
                gatewayStore: gatewayStore,
                updater: updater,
                onOpenDestination: { destination in
                    selectedRawValue = destination.rawValue
                    openWindow(id: "main-window")
                    NSApp.activate(ignoringOtherApps: true)
                }
            )
        } label: {
            OPLMenuBarBadgedLabel(hasUpdate: updater.hasAvailableUpdate || gatewayStore.hasPendingModelChanges) {
                Image(systemName: "network.badge.shield.half.filled")
            }
        }
        .menuBarExtraStyle(.window)

        Settings {
            SettingsView(store: store, updater: updater)
        }
    }
}
