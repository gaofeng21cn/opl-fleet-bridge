import AppKit
import Darwin
import Foundation

public struct BoundedDeduplicationSet<Element: Hashable & Sendable>: Sendable {
    public let capacity: Int
    private var members: Set<Element> = []
    private var order: [Element] = []

    public init(capacity: Int = 256) {
        self.capacity = max(1, capacity)
    }

    public var count: Int { members.count }

    public func contains(_ element: Element) -> Bool {
        members.contains(element)
    }

    @discardableResult
    public mutating func insert(_ element: Element) -> Bool {
        guard !members.contains(element) else { return false }
        if order.count >= capacity {
            let evicted = order.removeFirst()
            members.remove(evicted)
        }
        members.insert(element)
        order.append(element)
        return true
    }
}

public enum EmbeddedLifecycle {
    public static var enabled: Bool {
        ProcessInfo.processInfo.environment["OPL_FLEET_BRIDGE_EMBEDDED"] == "1"
    }

    @MainActor
    public static func terminateApplicationOnSignal() -> DispatchSourceSignal {
        startParentWatchdogIfNeeded()
        signal(SIGPIPE, SIG_IGN)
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

    /// Rotates an append-only log file to `<logPath>.1` when its size exceeds `maxBytes`.
    public static func rotateLogFileIfNeeded(
        at logPath: String,
        maxBytes: UInt64 = 10 * 1024 * 1024,
        permissions: Int = 0o600
    ) {
        let fm = FileManager.default
        let url = URL(fileURLWithPath: logPath)
        let dir = url.deletingLastPathComponent()
        if !fm.fileExists(atPath: dir.path) {
            try? fm.createDirectory(at: dir, withIntermediateDirectories: true)
        }
        if let attrs = try? fm.attributesOfItem(atPath: logPath),
           let size = attrs[.size] as? UInt64,
           size > maxBytes {
            let rotated = "\(logPath).1"
            try? fm.removeItem(atPath: rotated)
            try? fm.moveItem(atPath: logPath, toPath: rotated)
        }
        if !fm.fileExists(atPath: logPath) {
            fm.createFile(atPath: logPath, contents: nil, attributes: [.posixPermissions: permissions])
        }
    }

    /// Lists live processes owned by `uid` in-kernel via `proc_listallpids` + `proc_pidinfo`
    /// without spawning `/bin/ps` (`SE-R2`).
    public static func listUserProcesses(uid: uid_t = getuid()) -> [(pid: pid_t, ppid: pid_t)] {
        let estimated = proc_listallpids(nil, 0)
        guard estimated > 0 else { return [] }
        let capacity = Int(estimated) + 64
        var pids = [pid_t](repeating: 0, count: capacity)
        let bytes = pids.withUnsafeMutableBufferPointer { buf -> Int32 in
            guard let base = buf.baseAddress else { return 0 }
            return proc_listallpids(base, Int32(capacity * MemoryLayout<pid_t>.stride))
        }
        guard bytes > 0 else { return [] }
        let count = min(capacity, Int(bytes) / MemoryLayout<pid_t>.stride)
        let infoSize = Int32(MemoryLayout<proc_bsdinfo>.stride)
        var out: [(pid: pid_t, ppid: pid_t)] = []
        out.reserveCapacity(count)
        for i in 0..<count {
            let pid = pids[i]
            guard pid > 1 else { continue }
            var info = proc_bsdinfo()
            let got = withUnsafeMutablePointer(to: &info) { ptr in
                proc_pidinfo(pid, PROC_PIDTBSDINFO, 0, ptr, infoSize)
            }
            guard got == infoSize, info.pbi_uid == uid else { continue }
            out.append((pid: pid, ppid: pid_t(info.pbi_ppid)))
        }
        return out
    }

    /// Collects all live descendant PIDs rooted at `rootPid` (excluding `rootPid` itself)
    /// using in-kernel `proc_pidinfo` (`SE-R2`, zero `/bin/ps` subprocesses).
    public static func descendantPIDs(of rootPid: pid_t) -> [pid_t] {
        guard rootPid > 1 else { return [] }
        var childrenByParent: [pid_t: [pid_t]] = [:]
        for entry in listUserProcesses() {
            childrenByParent[entry.ppid, default: []].append(entry.pid)
        }

        var result: [pid_t] = []
        var queue: [pid_t] = childrenByParent[rootPid] ?? []
        var visited: Set<pid_t> = [rootPid]
        while !queue.isEmpty {
            let next = queue.removeFirst()
            guard visited.insert(next).inserted else { continue }
            result.append(next)
            if let grand = childrenByParent[next] {
                queue.append(contentsOf: grand)
            }
        }
        return result
    }

    private static func isPidAlive(_ pid: pid_t) -> Bool {
        guard pid > 0 else { return false }
        return kill(pid, 0) == 0 || errno == EPERM
    }

    /// Terminates a root child process and its entire descendant tree with `SIGTERM`,
    /// escalating to `SIGKILL` after `graceSeconds` if any member remains alive.
    public static func terminateProcessTree(rootPid: pid_t, graceSeconds: TimeInterval = 2.0) {
        guard rootPid > 1 else { return }
        let descendants = descendantPIDs(of: rootPid)
        let targets = [rootPid] + descendants
        for pid in targets where isPidAlive(pid) {
            _ = kill(pid, SIGTERM)
        }
        let deadline = Date().addingTimeInterval(max(0.05, graceSeconds))
        while Date() < deadline {
            let currentTargets = Set(targets + descendantPIDs(of: rootPid))
            if !currentTargets.contains(where: { isPidAlive($0) }) {
                return
            }
            usleep(25_000)
        }
        let survivors = Set(targets + descendantPIDs(of: rootPid))
        for pid in survivors where isPidAlive(pid) {
            _ = kill(pid, SIGKILL)
        }
    }

    /// Runs a short-lived child process while draining stdout and stderr concurrently
    /// before `waitUntilExit()` so outputs larger than macOS's 64 KB pipe buffer cannot deadlock,
    /// and enforces a bounded deadline with `SIGTERM -> SIGKILL` escalation.
    public static func captureProcessOutput(
        _ executableURL: URL,
        arguments: [String] = [],
        environment: [String: String]? = nil,
        currentDirectoryURL: URL? = nil,
        timeoutSeconds: TimeInterval? = 30.0,
        sigkillGraceSeconds: TimeInterval = 1.5
    ) -> (terminationStatus: Int32, stdout: String, stderr: String)? {
        let process = Process()
        process.executableURL = executableURL
        process.arguments = arguments
        if let environment { process.environment = environment }
        if let currentDirectoryURL { process.currentDirectoryURL = currentDirectoryURL }

        let outPipe = Pipe()
        let errPipe = Pipe()
        process.standardOutput = outPipe
        process.standardError = errPipe

        let outBox = PipeDataBox()
        let errBox = PipeDataBox()
        let readers = DispatchGroup()
        readers.enter()
        DispatchQueue.global(qos: .userInitiated).async {
            outBox.data = outPipe.fileHandleForReading.readDataToEndOfFile()
            readers.leave()
        }
        readers.enter()
        DispatchQueue.global(qos: .userInitiated).async {
            errBox.data = errPipe.fileHandleForReading.readDataToEndOfFile()
            readers.leave()
        }

        do {
            try process.run()
        } catch {
            try? outPipe.fileHandleForWriting.close()
            try? errPipe.fileHandleForWriting.close()
            readers.wait()
            return nil
        }

        try? outPipe.fileHandleForWriting.close()
        try? errPipe.fileHandleForWriting.close()

        let timedOutBox = TimedOutFlagBox()
        var watchdog: DispatchWorkItem?
        if let timeoutSeconds, timeoutSeconds > 0 {
            let childPid = process.processIdentifier
            let item = DispatchWorkItem {
                guard process.isRunning else { return }
                timedOutBox.markTimedOut()
                terminateProcessTree(rootPid: childPid, graceSeconds: sigkillGraceSeconds)
            }
            watchdog = item
            DispatchQueue.global(qos: .utility).asyncAfter(
                deadline: .now() + timeoutSeconds,
                execute: item
            )
        }

        readers.wait()
        process.waitUntilExit()
        watchdog?.cancel()

        let status: Int32
        if timedOutBox.isTimedOut {
            status = 124
        } else {
            status = process.terminationReason == .exit ? process.terminationStatus : -1
        }
        return (
            status,
            String(data: outBox.data, encoding: .utf8) ?? "",
            String(data: errBox.data, encoding: .utf8) ?? ""
        )
    }
}

private final class PipeDataBox: @unchecked Sendable {
    var data = Data()
}

private final class TimedOutFlagBox: @unchecked Sendable {
    private let lock = NSLock()
    private var flag = false

    func markTimedOut() {
        lock.lock()
        flag = true
        lock.unlock()
    }

    var isTimedOut: Bool {
        lock.lock()
        defer { lock.unlock() }
        return flag
    }
}
