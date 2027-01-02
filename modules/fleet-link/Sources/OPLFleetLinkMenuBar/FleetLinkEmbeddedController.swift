#if os(macOS)
import Foundation

/// In-process controller for OPL Fleet Link host supervision inside `OPLFleetBridge`.
@MainActor
public final class FleetLinkEmbeddedController {
    private var store: MenuBarStore?

    public var isRunning: Bool { store != nil }

    public init() {}

    public func start() {
        guard store == nil else { return }
        let s = MenuBarStore()
        s.start()
        store = s
    }

    public func stop() {
        guard let s = store else { return }
        s.stop()
        HostProcessSupervisor.stopEmbeddedHost()
        store = nil
    }
}
#endif
