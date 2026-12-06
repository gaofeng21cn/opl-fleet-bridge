import AppKit
import Foundation

public enum EmbeddedLifecycle {
    public static var enabled: Bool {
        ProcessInfo.processInfo.environment["OPL_FLEET_BRIDGE_EMBEDDED"] == "1"
    }

    @MainActor
    public static func terminateApplicationOnSignal() -> DispatchSourceSignal {
        signal(SIGTERM, SIG_IGN)
        let source = DispatchSource.makeSignalSource(signal: SIGTERM, queue: .main)
        source.setEventHandler { NSApp.terminate(nil) }
        source.resume()
        return source
    }
}
