#if os(macOS)
import Foundation

/// In-process controller for Pulse & Fuel telemetry inside `OPLFleetBridge`.
@MainActor
public final class PulseFuelEmbeddedController {
    private var store: MonitorStore?

    public var isRunning: Bool { store != nil }

    public init() {}

    public func start() {
        guard store == nil else { return }
        let s = MonitorStore()
        s.start()
        store = s
    }

    public func stop() {
        guard let s = store else { return }
        s.stop()
        store = nil
    }
}
#endif
