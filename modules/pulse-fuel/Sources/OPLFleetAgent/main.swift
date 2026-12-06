import AppKit

MainActor.assumeIsolated {
  ProcessInfo.processInfo.disableAutomaticTermination("OPL Fleet Agent background telemetry")
  ProcessInfo.processInfo.disableSuddenTermination()
  UserDefaults.standard.set(false, forKey: "NSQuitAlwaysKeepsWindows")
  let app = NSApplication.shared
  app.setActivationPolicy(.accessory)
  let store = MonitorStore()
  let updater = AppUpdater()
  let delegate = OPLFleetAgentAppDelegate()
  delegate.configure(store: store, updater: updater)
  app.delegate = delegate
  store.start()
  withExtendedLifetime((delegate, store, updater)) {
    app.run()
  }
}
