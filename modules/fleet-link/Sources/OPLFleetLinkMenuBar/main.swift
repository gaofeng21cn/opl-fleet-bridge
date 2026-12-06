#if os(macOS)
import AppKit

MainActor.assumeIsolated {
    ProcessInfo.processInfo.disableAutomaticTermination("OPL Fleet Link background host")
    ProcessInfo.processInfo.disableSuddenTermination()
    UserDefaults.standard.set(false, forKey: "NSQuitAlwaysKeepsWindows")
    let app = NSApplication.shared
    app.setActivationPolicy(.accessory)
    let store = MenuBarStore()
    let updater = AppUpdater()
    let delegate = MenuBarAppDelegate()
    delegate.configure(store: store, updater: updater)
    app.delegate = delegate
    store.start()
    withExtendedLifetime((delegate, store, updater)) {
        app.run()
    }
}
#endif
