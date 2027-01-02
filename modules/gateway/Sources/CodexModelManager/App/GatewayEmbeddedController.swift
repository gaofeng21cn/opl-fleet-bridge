#if os(macOS)
import AppKit
import BridgePanels
import CodexModelCore
import OPLMacMenuBarKit
import SwiftUI

/// In-process controller & native window host for OPL Gateway Companion inside `OPLFleetBridge`.
@MainActor
public final class GatewayEmbeddedController {
    private var workerTask: Task<Void, Never>?
    private var windowController: NSWindowController?
    private var catalogStore: CatalogStore?
    private var gatewayStore: GatewayCompanionStore?
    private var selectedRawValue: String = SidebarDestination.gateway.rawValue

    public var isRunning: Bool { workerTask != nil }

    public init() {}

    public func start() {
        guard workerTask == nil else { return }
        KeychainSecretStore.disableUserInteractionForCurrentProcess()
        let store = GatewayCompanionStore(listenForBridgeActions: true)
        gatewayStore = store
        workerTask = Task { @MainActor in
            while !Task.isCancelled {
                await store.runBridgeHeartbeatTick()
                try? await Task.sleep(for: .seconds(5))
            }
        }
    }

    public func stop() {
        workerTask?.cancel()
        workerTask = nil
        windowController?.close()
        windowController = nil
        gatewayStore = nil
        catalogStore = nil
    }

    public func openWindow(updater: OPLAppUpdater) {
        if let wc = windowController, let win = wc.window {
            win.makeKeyAndOrderFront(nil)
            NSApp.activate(ignoringOtherApps: true)
            return
        }
        let cStore = catalogStore ?? CatalogStore()
        let gStore = gatewayStore ?? GatewayCompanionStore(listenForBridgeActions: true)
        catalogStore = cStore
        gatewayStore = gStore
        let binding = Binding<String>(
            get: { [weak self] in self?.selectedRawValue ?? SidebarDestination.gateway.rawValue },
            set: { [weak self] in self?.selectedRawValue = $0 }
        )
        let root = ContentView(
            store: cStore,
            gatewayStore: gStore,
            updater: updater,
            selectedRawValue: binding
        )
        .frame(minWidth: 960, minHeight: 620)
        let win = NSWindow(
            contentRect: NSRect(x: 0, y: 0, width: 1160, height: 740),
            styleMask: [.titled, .closable, .miniaturizable, .resizable],
            backing: .buffered,
            defer: false
        )
        win.title = "OPL Gateway Companion"
        win.contentView = NSHostingView(rootView: root)
        win.isReleasedWhenClosed = false
        win.center()
        let wc = NSWindowController(window: win)
        windowController = wc
        wc.showWindow(nil)
        NSApp.activate(ignoringOtherApps: true)
    }
}
#endif
