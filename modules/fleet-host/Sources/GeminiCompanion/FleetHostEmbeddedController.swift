#if os(macOS)
import Foundation

/// In-process controller for OPL Fleet Host (`agent-daemon` + MCP symlinks) inside `OPLFleetBridge`.
@MainActor
public final class FleetHostEmbeddedController {
    private var delegate: OPLGeminiCompanionMenuDelegate?

    public var isRunning: Bool { delegate != nil }

    public init() {}

    public func start() {
        guard delegate == nil else { return }
        let d = OPLGeminiCompanionMenuDelegate()
        d.startEmbedded()
        delegate = d
    }

    public func stop() {
        guard let d = delegate else { return }
        d.stopEmbedded()
        delegate = nil
    }
}
#endif
