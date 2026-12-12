#if os(macOS)
import CryptoKit
import Darwin
import Foundation

// Shared by OPLFleetBridgeKit and the standalone Fleet Bridge build.
// Source of truth: opl-menubar-kit/Sources/OPLFleetBridgeKit/FleetBridgeActions.swift.
extension FleetBridgeBus {
    public enum DeliveryError: Error {
        /// The receiver declined an operation (for example, invalid credentials).
        /// A new user request gets a fresh ID. Never replay a refused login.
        case rejected
    }

    private enum Outcome: String {
        case accepted, rejected
    }

    func writeDataAtomically(_ data: Data, to targetURL: URL, permissions: mode_t = 0o600) throws {
        let parent = targetURL.deletingLastPathComponent()
        try ensurePrivateDirectory(parent)
        let pid = ProcessInfo.processInfo.processIdentifier
        let tempURL = parent.appendingPathComponent(".\(targetURL.lastPathComponent).tmp.\(pid).\(UUID().uuidString)")
        let fd = Darwin.open(tempURL.path, O_WRONLY | O_CREAT | O_EXCL | O_CLOEXEC, permissions)
        guard fd >= 0 else {
            throw POSIXError(POSIXErrorCode(rawValue: errno) ?? .EIO)
        }
        var closed = false
        defer {
            if !closed { _ = Darwin.close(fd) }
            try? FileManager.default.removeItem(at: tempURL)
        }
        try data.withUnsafeBytes { rawBuffer in
            guard let base = rawBuffer.baseAddress else { return }
            var offset = 0
            while offset < rawBuffer.count {
                let written = Darwin.write(fd, base.advanced(by: offset), rawBuffer.count - offset)
                if written < 0 {
                    if errno == EINTR { continue }
                    throw POSIXError(POSIXErrorCode(rawValue: errno) ?? .EIO)
                }
                offset += written
            }
        }
        _ = Darwin.fchmod(fd, permissions)
        if Darwin.fcntl(fd, F_FULLFSYNC) == -1 {
            guard Darwin.fsync(fd) == 0 else { throw POSIXError(.EIO) }
        }
        closed = true
        if Darwin.close(fd) != 0 {
            throw POSIXError(POSIXErrorCode(rawValue: errno) ?? .EIO)
        }
        if Darwin.rename(tempURL.path, targetURL.path) != 0 {
            throw POSIXError(POSIXErrorCode(rawValue: errno) ?? .EIO)
        }
        let dirFD = Darwin.open(parent.path, O_RDONLY | O_CLOEXEC)
        if dirFD >= 0 {
            _ = Darwin.fsync(dirFD)
            _ = Darwin.close(dirFD)
        }
    }

    public func enqueueAction(_ command: FleetBridgeActionCommand) throws {
        try ensurePrivateDirectory(baseDirectoryURL)
        let encoder = JSONEncoder()
        encoder.dateEncodingStrategy = .iso8601
        // Never replace a pending command while another process is claiming it.
        let name = "\(command.targetSlot.rawValue)-\(Int(command.createdAt.timeIntervalSince1970 * 1000))-\(UUID().uuidString).json"
        try writeDataAtomically(try encoder.encode(command), to: actionsDirectoryURL.appendingPathComponent(name))
    }

    private func pendingActions(
        for slot: FleetBridgeSlotID, pidChecker: (Int32) -> Bool
    ) -> [URL] {
        let prefix = "\(slot.rawValue)-"
        let entries = (try? FileManager.default.contentsOfDirectory(at: actionsDirectoryURL, includingPropertiesForKeys: nil)) ?? []
        return entries.filter { url in
            let name = url.lastPathComponent
            if name.hasPrefix(prefix) && name.hasSuffix(".json") { return true }
            // Adopt orphaned claims from earlier releases. Never steal from a slow live owner.
            guard name.hasPrefix(".\(prefix)"), let marker = name.range(of: ".json.inflight."),
                  let raw = name[marker.upperBound...].split(separator: ".").first,
                  let pid = Int32(raw), pid > 0 else { return false }
            return !pidChecker(pid)
        }.sorted { $0.lastPathComponent < $1.lastPathComponent }
    }

    public func hasPendingActions(
        for slotId: FleetBridgeSlotID, pidChecker: (Int32) -> Bool = FleetBridgeBus.isProcessAlive
    ) -> Bool {
        !pendingActions(for: slotId, pidChecker: pidChecker).isEmpty
    }

    private struct Claim {
        let command: FleetBridgeActionCommand
        let pending: URL
        let running: URL
        let completed: URL

        func restore() {
            _ = Darwin.rename(running.path, pending.path)
        }
    }

    // A non-blocking slot lock spans each handler, including suspension. The kernel
    // releases it on process exit, so a second reader cannot outrun an active one.
    private final class Batch {
        let fd: Int32
        let entries: [URL]
        let slot: FleetBridgeSlotID
        let directory: URL

        init?(_ bus: FleetBridgeBus, slot: FleetBridgeSlotID, pidChecker: (Int32) -> Bool) {
            directory = bus.actionsDirectoryURL
            guard FileManager.default.fileExists(atPath: directory.path) else { return nil }
            let lock = directory.appendingPathComponent(".\(slot.rawValue).lock")
            let descriptor = Darwin.open(lock.path, O_RDWR | O_CREAT | O_CLOEXEC | O_NOFOLLOW, 0o600)
            guard descriptor >= 0 else { return nil }
            guard flock(descriptor, LOCK_EX | LOCK_NB) == 0 else {
                Darwin.close(descriptor)
                return nil
            }
            self.fd = descriptor
            self.slot = slot
            self.entries = bus.pendingActions(for: slot, pidChecker: pidChecker)
            guard !entries.isEmpty else { return nil }
            let prefix = ".\(slot.rawValue).done."
            let now = Date()
            for entry in (try? FileManager.default.contentsOfDirectory(at: directory, includingPropertiesForKeys: nil)) ?? [] {
                let name = entry.lastPathComponent
                guard name.hasPrefix(prefix), let date = try? entry.resourceValues(forKeys: [.contentModificationDateKey]).contentModificationDate,
                      now.timeIntervalSince(date) > 300 else { continue }
                try? FileManager.default.removeItem(at: entry)
            }
        }

        deinit { Darwin.close(fd) }

        func claim(_ url: URL, now: Date, maxAge: TimeInterval) -> Claim? {
            let manager = FileManager.default
            let decoder = JSONDecoder()
            decoder.dateDecodingStrategy = .iso8601
            let file = url.lastPathComponent
            let name = file.hasPrefix(".") ? String(file.dropFirst()).components(separatedBy: ".inflight.")[0] : file
            let pending = directory.appendingPathComponent(name)
            let running = directory.appendingPathComponent(".\(name).inflight.\(getpid()).\(Int(now.timeIntervalSince1970 * 1000)).\(UUID().uuidString.prefix(8))")
            guard Darwin.rename(url.path, running.path) == 0 else { return nil }
            guard let data = try? Data(contentsOf: running) else {
                _ = Darwin.rename(running.path, pending.path)
                return nil
            }
            guard let command = try? decoder.decode(FleetBridgeActionCommand.self, from: data),
                  command.targetSlot == slot, now.timeIntervalSince(command.createdAt) <= maxAge else {
                try? manager.removeItem(at: running)
                return nil
            }
            let key = SHA256.hash(data: Data(command.id.utf8)).map { String(format: "%02x", $0) }.joined()
            let completed = directory.appendingPathComponent(".\(slot.rawValue).done.\(key)")
            guard !manager.fileExists(atPath: completed.path) else {
                try? manager.removeItem(at: running)
                return nil
            }
            return Claim(command: command, pending: pending, running: running, completed: completed)
        }
    }

    private func finish(_ claim: Claim, outcome: Outcome) -> Bool {
        do {
            // Persist only the command identity. Never retain credentials in tombstones.
            try writeDataAtomically(Data(outcome.rawValue.utf8), to: claim.completed)
            try FileManager.default.removeItem(at: claim.running)
            return true
        } catch {
            claim.restore()
            NSLog("Fleet Bridge action acknowledgment failed (%d)", (error as NSError).code)
            return false
        }
    }

    @discardableResult
    public func consumeActions(
        for slotId: FleetBridgeSlotID, maxAgeSeconds: TimeInterval = 60, now: Date = Date(),
        pidChecker: (Int32) -> Bool = FleetBridgeBus.isProcessAlive,
        handler: ((FleetBridgeActionCommand) throws -> Void)? = nil
    ) rethrows -> [FleetBridgeActionCommand] {
        guard let batch = Batch(self, slot: slotId, pidChecker: pidChecker) else { return [] }
        defer { withExtendedLifetime(batch) {} }
        var commands: [FleetBridgeActionCommand] = []
        for entry in batch.entries {
            guard let claim = batch.claim(entry, now: now, maxAge: maxAgeSeconds) else { continue }
            do { try handler?(claim.command) }
            catch { claim.restore(); throw error }
            guard finish(claim, outcome: .accepted) else { break }
            commands.append(claim.command)
        }
        return commands
    }

    @discardableResult
    public func processActions(
        for slot: FleetBridgeSlotID, maxAgeSeconds: TimeInterval = 60,
        isolation: isolated (any Actor)? = #isolation,
        handler: (FleetBridgeActionCommand) async throws -> Void
    ) async rethrows -> Int {
        guard let batch = Batch(self, slot: slot, pidChecker: FleetBridgeBus.isProcessAlive) else { return 0 }
        defer { withExtendedLifetime(batch) {} }
        var count = 0
        for entry in batch.entries {
            if Task.isCancelled { break }
            guard let claim = batch.claim(entry, now: Date(), maxAge: maxAgeSeconds) else { continue }
            do {
                try await handler(claim.command)
            } catch {
                if case DeliveryError.rejected = error {
                    _ = finish(claim, outcome: .rejected)
                } else {
                    claim.restore()
                }
                throw error
            }
            // A suspended operation can return normally after cancellation.
            guard !Task.isCancelled else {
                claim.restore()
                break
            }
            guard finish(claim, outcome: .accepted) else { break }
            count += 1
        }
        return count
    }

    // Compatibility for clients that explicitly take ownership of the returned commands.
    public func drainActions(for slotId: FleetBridgeSlotID, maxAgeSeconds: TimeInterval = 60) -> [FleetBridgeActionCommand] {
        consumeActions(for: slotId, maxAgeSeconds: maxAgeSeconds)
    }
}
#endif
