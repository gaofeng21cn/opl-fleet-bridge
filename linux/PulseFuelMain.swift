import Foundation

@main
enum PulseFuelMain {
    static func main() async throws {
        let scanner = MultiSourceSessionScanner(configuration: .resolve())
        let encoder = JSONEncoder()
        encoder.dateEncodingStrategy = .iso8601
        let environment = ProcessInfo.processInfo.environment
        let state = environment["OPL_FLEET_BRIDGE_STATE_DIR"].map { URL(fileURLWithPath: $0) }
            ?? FileManager.default.homeDirectoryForCurrentUser.appendingPathComponent(".local/state/opl-fleet/bridge")
        let folder = state.appendingPathComponent("slots")
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
        let destination = folder.appendingPathComponent("agent.json")
        repeat {
            let snapshot = await scanner.refresh()
            let payload: [String: Any] = [
                "tokensPerSecond": snapshot.combined.oneMinute.tokensPerSecond,
                "activeSessions": snapshot.combined.activeSessions,
                "sources": try JSONSerialization.jsonObject(with: encoder.encode(snapshot.sources)),
                "status": snapshot.combined.status.rawValue,
            ]
            let slot: [String: Any] = [
                "schema": "opl.fleet.bridge.slot.v1", "slotId": "agent",
                "pid": ProcessInfo.processInfo.processIdentifier, "priority": 80, "canLead": false,
                "appName": "OPL Fleet Bridge", "updatedAt": ISO8601DateFormatter().string(from: Date()),
                "agent": payload,
            ]
            try JSONSerialization.data(withJSONObject: slot).write(to: destination, options: .atomic)
            if CommandLine.arguments.contains("--once") { return }
            try await Task.sleep(for: .seconds(3))
        } while !Task.isCancelled
    }
}
