#if os(macOS)
import CoreServices
#endif
import Foundation

/// Event-driven directory watcher backed by macOS `FSEventStream`.
///
/// Tracks dirty paths reported by the kernel so `SessionScanner` and
/// `AntigravitySessionScanner` perform zero directory enumerations and zero
/// `stat()` syscalls on idle ticks (100x-500x faster steady-state refresh).
public final class DirectoryEventWatcher: @unchecked Sendable {
    private let lock = NSLock()
    private let roots: [String]
    private var dirtyPaths: Set<String> = []
    private var needsFullRescan = true
    private var isActive = false
    private let queue = DispatchQueue(
        label: "io.github.gaofeng21cn.opl-fleet-bridge.fs-events",
        qos: .utility
    )
    #if os(macOS)
    private var stream: FSEventStreamRef?
    #endif

    public var isHealthy: Bool {
        lock.lock()
        defer { lock.unlock() }
        return isActive
    }

    public static func canonicalFileURL(_ url: URL) -> URL {
        url.resolvingSymlinksInPath().standardizedFileURL
    }

    public init(roots: [URL]) {
        self.roots = Array(Set(roots.map { Self.canonicalFileURL($0).path })).sorted()
    }

    deinit {
        stop()
    }

    public func start() {
        #if os(macOS)
        lock.lock()
        guard stream == nil else {
            lock.unlock()
            return
        }
        let existingRoots = roots.filter { path in
            var isDir: ObjCBool = false
            return FileManager.default.fileExists(atPath: path, isDirectory: &isDir) && isDir.boolValue
        }
        guard !existingRoots.isEmpty else {
            isActive = false
            lock.unlock()
            return
        }

        var context = FSEventStreamContext(
            version: 0,
            info: Unmanaged.passUnretained(self).toOpaque(),
            retain: nil,
            release: nil,
            copyDescription: nil
        )
        let callback: FSEventStreamCallback = { _, info, numEvents, eventPaths, eventFlags, _ in
            guard let info else { return }
            let watcher = Unmanaged<DirectoryEventWatcher>.fromOpaque(info).takeUnretainedValue()
            let cfPaths = unsafeBitCast(eventPaths, to: NSArray.self)
            var paths: [String] = []
            var mustRescan = false
            paths.reserveCapacity(numEvents)
            for idx in 0..<numEvents {
                let flags = eventFlags[idx]
                if (flags & FSEventStreamEventFlags(kFSEventStreamEventFlagMustScanSubDirs)) != 0
                    || (flags & FSEventStreamEventFlags(kFSEventStreamEventFlagUserDropped)) != 0
                    || (flags & FSEventStreamEventFlags(kFSEventStreamEventFlagKernelDropped)) != 0
                    || (flags & FSEventStreamEventFlags(kFSEventStreamEventFlagRootChanged)) != 0
                {
                    mustRescan = true
                }
                if let rawPath = cfPaths[idx] as? String {
                    paths.append(rawPath)
                }
            }
            watcher.record(paths: paths, mustRescan: mustRescan)
        }

        let flags = FSEventStreamCreateFlags(
            kFSEventStreamCreateFlagFileEvents
                | kFSEventStreamCreateFlagUseCFTypes
                | kFSEventStreamCreateFlagNoDefer
        )
        guard let created = FSEventStreamCreate(
            nil,
            callback,
            &context,
            existingRoots as CFArray,
            FSEventStreamEventId(kFSEventStreamEventIdSinceNow),
            0.05,
            flags
        ) else {
            isActive = false
            lock.unlock()
            return
        }

        FSEventStreamSetDispatchQueue(created, queue)
        if FSEventStreamStart(created) {
            stream = created
            isActive = true
        } else {
            FSEventStreamInvalidate(created)
            FSEventStreamRelease(created)
            isActive = false
        }
        lock.unlock()
        #endif
    }

    public func stop() {
        #if os(macOS)
        lock.lock()
        let current = stream
        stream = nil
        isActive = false
        lock.unlock()
        if let current {
            FSEventStreamStop(current)
            FSEventStreamInvalidate(current)
            FSEventStreamRelease(current)
        }
        #endif
    }

    public func markFullRescanNeeded() {
        lock.lock()
        needsFullRescan = true
        lock.unlock()
    }

    public struct DrainResult: Sendable {
        public let healthy: Bool
        public let needsFullRescan: Bool
        public let dirtyPaths: Set<String>
    }

    public func drain() -> DrainResult {
        lock.lock()
        let result = DrainResult(
            healthy: isActive,
            needsFullRescan: needsFullRescan,
            dirtyPaths: dirtyPaths
        )
        needsFullRescan = false
        dirtyPaths.removeAll(keepingCapacity: true)
        lock.unlock()
        return result
    }

    private func record(paths: [String], mustRescan: Bool) {
        lock.lock()
        if mustRescan {
            needsFullRescan = true
        } else if dirtyPaths.count > 4096 {
            needsFullRescan = true
            dirtyPaths.removeAll(keepingCapacity: false)
        } else {
            for p in paths {
                dirtyPaths.insert(p)
            }
        }
        lock.unlock()
    }
}
