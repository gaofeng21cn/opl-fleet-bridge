import AppKit
import OPLFleetAgentCore
import BridgePanels
import OPLMacMenuBarKit
import SwiftUI

struct AgentPopoverContainerView: View {
  @ObservedObject var store: MonitorStore
  @ObservedObject var updater: AppUpdater

  var body: some View {
    if store.bridgeState.isUnifiedBridgeMode {
      FleetBridgeUnifiedPopover(
        state: store.bridgeState,
        selectedTab: $store.bridgeSelectedTab,
        updater: updater,
        appName: OPLFleetAgentProtocol.productName,
        notificationsEnabled: store.fleetNotificationsEnabled,
        onSendAction: { cmd in store.sendBridgeAction(cmd) },
        onToggleCooperation: { enabled in store.setBridgeCooperationEnabled(enabled) },
        onSelectStripMode: { mode in store.setBridgeStripMode(mode) },
        onToggleNotifications: { enabled in store.setFleetNotificationsEnabled(enabled) },
        onRefresh: { Task { await store.forceRefresh() } },
        onQuit: { store.quit() },
        isRefreshing: store.isRefreshing
      ) {
        Button("打开 Codex 会话目录", action: store.openSessionsDirectory)
        Button("打开 Antigravity 会话目录", action: store.openAntigravityDirectory)
        Button("打开 Gateway 配置…", action: store.openGatewayConfigurator)
      }
    } else {
      MonitorPanel()
        .environmentObject(store)
        .environmentObject(updater)
        .oplMenuBarSurface()
    }
  }
}
