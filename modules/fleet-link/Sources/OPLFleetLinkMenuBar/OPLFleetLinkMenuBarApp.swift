#if os(macOS)
import AppKit
import Combine
import BridgePanels
import OPLMacMenuBarKit
import SwiftUI

struct LinkPopoverContainerView: View {
    @ObservedObject var store: MenuBarStore
    @ObservedObject var updater: AppUpdater

    var body: some View {
        if store.bridgeState.isUnifiedBridgeMode {
            FleetBridgeUnifiedPopover(
                state: store.bridgeState,
                selectedTab: $store.bridgeSelectedTab,
                updater: updater,
                appName: "OPL Fleet Link",
                notificationsEnabled: store.fleetNotificationsEnabled,
                onSendAction: { cmd in store.sendBridgeAction(cmd) },
                onToggleCooperation: { enabled in store.toggleSingleIconCooperation(enabled) },
                onSelectStripMode: { mode in store.setBridgeStripMode(mode) },
                onToggleNotifications: { enabled in store.setFleetNotificationsEnabled(enabled) },
                onRefresh: { Task { await store.refreshOnce(sendHeartbeat: true) } },
                onQuit: { store.quitEverything() }
            ) {
                Button("查看宿主远控日志", action: store.openHostLogs)
                Button("重启远控后台服务", action: store.restartDaemon)
            }
        } else {
            MenuBarPanelView(store: store, updater: updater)
                .oplMenuBarSurface()
        }
    }
}

@MainActor
final class MenuBarAppDelegate: NSObject, NSApplicationDelegate {
    var store: MenuBarStore?
    private var updater: AppUpdater?
    private var signalSource: DispatchSourceSignal?
    private var statusItem: NSStatusItem?
    private let popover = NSPopover()
    private var cancellables: Set<AnyCancellable> = []

    func configure(store: MenuBarStore, updater: AppUpdater) {
        self.store = store
        self.updater = updater
        updater.onStateChange = { [weak self] in
            self?.syncStatusItemAppearance()
        }
    }

    func applicationDidFinishLaunching(_ notification: Notification) {
        ProcessInfo.processInfo.disableAutomaticTermination("OPL Fleet Link background host")
        ProcessInfo.processInfo.disableSuddenTermination()
        NSApp.setActivationPolicy(.accessory)

        if EmbeddedLifecycle.enabled {
            signalSource = EmbeddedLifecycle.terminateApplicationOnSignal()
            return
        }
        guard let store, let updater else { return }

        let item = NSStatusBar.system.statusItem(withLength: NSStatusItem.variableLength)
        if let button = item.button {
            button.target = self
            button.action = #selector(statusItemClicked(_:))
            button.sendAction(on: [.leftMouseUp, .rightMouseUp])
        }
        statusItem = item

        popover.behavior = .transient
        popover.animates = true
        popover.contentViewController = OPLPopoverSizingHostingController(
            rootView: LinkPopoverContainerView(store: store, updater: updater),
            popover: popover
        )

        Publishers.CombineLatest4(
            store.$bridgeYieldedToLeader,
            store.$isIconHidden,
            store.$visualMode,
            store.$runningCount
        )
        .receive(on: RunLoop.main)
        .sink { [weak self] _, _, _, _ in
            self?.syncStatusItemAppearance()
        }
        .store(in: &cancellables)

        store.$bridgeState
            .receive(on: RunLoop.main)
            .sink { [weak self] _ in
                self?.syncStatusItemAppearance()
            }
            .store(in: &cancellables)

        syncStatusItemAppearance()
    }

    private func syncStatusItemAppearance() {
        guard let store, let updater, let item = statusItem else { return }
        let visible = store.shouldInsertMenuBarItem
        if !visible && popover.isShown {
            popover.performClose(nil)
        }
        item.isVisible = visible
        guard visible, let button = item.button else {
            if item.button?.toolTip != nil { item.button?.toolTip = nil }
            return
        }

        let nextTooltip: String
        if store.bridgeState.isUnifiedBridgeMode {
            let symbolName = store.bridgeState.hasAttentionWarning
                ? "exclamationmark.triangle.fill"
                : store.bridgeState.statusSymbolName
            let strip = store.bridgeState.stripText
            let cfg = NSImage.SymbolConfiguration(pointSize: 13, weight: .medium)
            if let img = NSImage(systemSymbolName: symbolName, accessibilityDescription: "OPL Fleet Bridge")?
                .withSymbolConfiguration(cfg)
            {
                img.isTemplate = true
                button.image = OPLMenuBarUpdateBadge.badgedImage(
                    base: img,
                    hasUpdate: updater.hasAvailableUpdate
                )
            }
            button.imagePosition = strip.isEmpty ? .imageOnly : .imageLeading
            button.title = strip.isEmpty ? "" : " \(strip)"
            nextTooltip = updater.tooltip(base: "OPL Fleet Bridge · \(strip)")
        } else {
            let baseImg = MenuBarIconRenderer.render(mode: store.visualMode)
            button.image = OPLMenuBarUpdateBadge.badgedImage(
                base: baseImg,
                hasUpdate: updater.hasAvailableUpdate
            )
            if store.visualMode == .appAndLinkActive && store.runningCount > 0 {
                button.imagePosition = .imageLeading
                button.title = " \(store.runningCount)"
            } else {
                button.imagePosition = .imageOnly
                button.title = ""
            }
            nextTooltip = updater.tooltip(base: store.toolTipText)
        }
        if button.toolTip != nextTooltip {
            button.toolTip = nextTooltip
        }
    }

    @objc private func statusItemClicked(_ sender: AnyObject?) {
        if popover.isShown {
            popover.performClose(nil)
        } else if let button = statusItem?.button {
            let currentStore = self.store
            Task { await currentStore?.refreshOnce(sendHeartbeat: false) }
            popover.show(relativeTo: button.bounds, of: button, preferredEdge: .minY)
            NSApp.activate(ignoringOtherApps: true)
        }
    }

    func applicationShouldHandleReopen(_ sender: NSApplication, hasVisibleWindows flag: Bool) -> Bool {
        if let store, !store.shouldInsertMenuBarItem {
            store.requestLeaderOpenPopover()
            return true
        }
        syncStatusItemAppearance()
        if let button = statusItem?.button, !popover.isShown {
            popover.show(relativeTo: button.bounds, of: button, preferredEdge: .minY)
            NSApp.activate(ignoringOtherApps: true)
        }
        return true
    }

    func application(_ application: NSApplication, open urls: [URL]) {
        if urls.contains(where: { $0.scheme == "opllink-menubar" }) {
            store?.showMenuBarIcon()
            syncStatusItemAppearance()
        }
    }

    func applicationWillTerminate(_ notification: Notification) {
        store?.stop()
        HostProcessSupervisor.stopEmbeddedHost()
    }
}
#endif
