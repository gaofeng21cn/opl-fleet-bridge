import AppKit
import Darwin
import Foundation

public enum EmbeddedLifecycle {
    public static var enabled: Bool {
        ProcessInfo.processInfo.environment["OPL_FLEET_BRIDGE_EMBEDDED"] == "1"
    }

    @MainActor
    public static func terminateApplicationOnSignal() -> DispatchSourceSignal {
        startParentWatchdogIfNeeded()
        signal(SIGTERM, SIG_IGN)
        let source = DispatchSource.makeSignalSource(signal: SIGTERM, queue: .main)
        source.setEventHandler { NSApp.terminate(nil) }
        source.resume()
        return source
    }

    @MainActor
    private static func startParentWatchdogIfNeeded() {
        guard enabled else { return }
        let environment = ProcessInfo.processInfo.environment
        guard let rawParent = environment["OPL_FLEET_BRIDGE_PARENT_PID"],
              let parentPID = Int32(rawParent), parentPID > 1 else { return }
        Timer.scheduledTimer(withTimeInterval: 2, repeats: true) { _ in
            let parentIsAlive = kill(parentPID, 0) == 0 || errno == EPERM
            if !parentIsAlive || getppid() == 1 {
                NSApp.terminate(nil)
            }
        }
    }
}
