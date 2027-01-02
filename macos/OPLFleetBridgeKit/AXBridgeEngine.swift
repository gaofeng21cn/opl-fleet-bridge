#if os(macOS)
@preconcurrency import ApplicationServices
import Darwin
import Foundation

/// Shared high-performance macOS Accessibility engine used by both
/// `GeminiAutoApprover` and `GeminiTaskDispatcher`.
///
/// Key optimizations over sequential `AXUIElementCopyAttributeValue` loops:
/// 1. `copyAttributes` batches 6-8 properties per node into a single Mach IPC round-trip
///    via `AXUIElementCopyMultipleAttributeValues`.
/// 2. `searchElements` invokes `AXUIElementsForSearchPredicate` so Chromium/WebKit/AppKit
///    filter nodes in-process on the target app side in 1 Mach RPC.
/// 3. `AXUnixSocketServer` provides a 0600 Unix domain socket NDJSON IPC channel (<0.2ms RTT)
///    so Node <-> Swift dispatch avoids disk req/res queues and 350ms main-thread polling.
public enum AXBridgeEngine {
    public struct NodeAttributes: Sendable {
        public let role: String
        public let subrole: String?
        public let title: String?
        public let label: String?
        public let value: String?
        public let identifier: String?
        public let enabled: Bool
        public let children: [AXUIElement]
    }

    nonisolated private static let coreAttributeNames: [CFString] = [
        kAXRoleAttribute as CFString,
        kAXSubroleAttribute as CFString,
        kAXTitleAttribute as CFString,
        kAXDescriptionAttribute as CFString,
        kAXValueAttribute as CFString,
        "AXIdentifier" as CFString,
        kAXEnabledAttribute as CFString,
        kAXChildrenAttribute as CFString,
    ]

    nonisolated private static let compactAttributeNames: [CFString] = [
        kAXRoleAttribute as CFString,
        kAXSubroleAttribute as CFString,
        kAXTitleAttribute as CFString,
        kAXDescriptionAttribute as CFString,
        "AXIdentifier" as CFString,
        kAXEnabledAttribute as CFString,
        kAXChildrenAttribute as CFString,
    ]

    /// Reads core attributes of an `AXUIElement` in a single Mach IPC round-trip.
    /// Falls back transparently to single-attribute queries only if batch API returns an error.
    nonisolated public static func copyAttributes(
        _ element: AXUIElement,
        includeValue: Bool = true,
        timeoutSeconds: Float = 0.25
    ) -> NodeAttributes? {
        _ = AXUIElementSetMessagingTimeout(element, timeoutSeconds)
        let attrs = includeValue ? coreAttributeNames : compactAttributeNames
        var rawValues: CFArray?
        let status = AXUIElementCopyMultipleAttributeValues(
            element,
            attrs as CFArray,
            [],
            &rawValues
        )
        if status == .success, let arr = rawValues as? [AnyObject], arr.count == attrs.count {
            func unwrapString(_ item: AnyObject) -> String? {
                if CFGetTypeID(item) == AXValueGetTypeID() { return nil }
                return item as? String
            }
            func unwrapBool(_ item: AnyObject, defaultValue: Bool) -> Bool {
                if CFGetTypeID(item) == AXValueGetTypeID() { return defaultValue }
                if let b = item as? Bool { return b }
                if let n = item as? NSNumber { return n.boolValue }
                return defaultValue
            }
            func unwrapElements(_ item: AnyObject) -> [AXUIElement] {
                if CFGetTypeID(item) == AXValueGetTypeID() { return [] }
                return (item as? [AXUIElement]) ?? []
            }

            let role = unwrapString(arr[0]) ?? ""
            let subrole = unwrapString(arr[1])
            let title = unwrapString(arr[2])
            let label = unwrapString(arr[3])
            if includeValue {
                return NodeAttributes(
                    role: role,
                    subrole: subrole,
                    title: title,
                    label: label,
                    value: unwrapString(arr[4]),
                    identifier: unwrapString(arr[5]),
                    enabled: unwrapBool(arr[6], defaultValue: true),
                    children: unwrapElements(arr[7])
                )
            }
            return NodeAttributes(
                role: role,
                subrole: subrole,
                title: title,
                label: label,
                value: nil,
                identifier: unwrapString(arr[4]),
                enabled: unwrapBool(arr[5], defaultValue: true),
                children: unwrapElements(arr[6])
            )
        }

        // Single-attribute fallback for non-compliant third-party elements.
        guard let role = copyString(element, attribute: kAXRoleAttribute as CFString) else {
            return nil
        }
        return NodeAttributes(
            role: role,
            subrole: copyString(element, attribute: kAXSubroleAttribute as CFString),
            title: copyString(element, attribute: kAXTitleAttribute as CFString),
            label: copyString(element, attribute: kAXDescriptionAttribute as CFString),
            value: includeValue ? copyString(element, attribute: kAXValueAttribute as CFString) : nil,
            identifier: copyString(element, attribute: "AXIdentifier" as CFString),
            enabled: copyBool(element, attribute: kAXEnabledAttribute as CFString, defaultValue: true),
            children: copyElements(element, attribute: kAXChildrenAttribute as CFString) ?? []
        )
    }

    /// Executes an in-target parameterized search predicate (`AXUIElementsForSearchPredicate`).
    /// Returns `nil` when the target app does not implement the attribute so callers can fall back.
    nonisolated public static func searchElements(
        root: AXUIElement,
        searchKey: String,
        visibleOnly: Bool = true,
        limit: Int = 60,
        timeoutSeconds: Float = 0.25
    ) -> [AXUIElement]? {
        _ = AXUIElementSetMessagingTimeout(root, timeoutSeconds)
        let predicate: [String: Any] = [
            "AXSearchKey": searchKey,
            "AXVisibleOnly": visibleOnly,
            "AXResultsLimit": limit,
        ]
        var raw: CFTypeRef?
        let status = AXUIElementCopyParameterizedAttributeValue(
            root,
            "AXUIElementsForSearchPredicate" as CFString,
            predicate as CFDictionary,
            &raw
        )
        guard status == .success, let arr = raw as? [AXUIElement] else {
            return nil
        }
        return arr
    }

    nonisolated public static func copyString(_ element: AXUIElement, attribute: CFString) -> String? {
        var raw: CFTypeRef?
        guard AXUIElementCopyAttributeValue(element, attribute, &raw) == .success,
              let value = raw else {
            return nil
        }
        return value as? String
    }

    nonisolated public static func copyBool(_ element: AXUIElement, attribute: CFString, defaultValue: Bool) -> Bool {
        var raw: CFTypeRef?
        guard AXUIElementCopyAttributeValue(element, attribute, &raw) == .success,
              let value = raw else {
            return defaultValue
        }
        if let b = value as? Bool { return b }
        if let n = value as? NSNumber { return n.boolValue }
        return defaultValue
    }

    nonisolated public static func copyElements(_ element: AXUIElement, attribute: CFString) -> [AXUIElement]? {
        var raw: CFTypeRef?
        guard AXUIElementCopyAttributeValue(element, attribute, &raw) == .success,
              let arr = raw as? [AXUIElement] else {
            return nil
        }
        return arr
    }

    nonisolated public static func copyActions(_ element: AXUIElement) -> [String] {
        var rawNames: CFArray?
        guard AXUIElementCopyActionNames(element, &rawNames) == .success,
              let names = rawNames as? [String] else {
            return []
        }
        return names
    }

    nonisolated public static func isAttributeSettable(_ element: AXUIElement, attribute: CFString) -> Bool {
        var settable: DarwinBoolean = false
        guard AXUIElementIsAttributeSettable(element, attribute, &settable) == .success else {
            return false
        }
        return settable.boolValue
    }

    /// Lightweight adaptive backoff sleep helper replacing rigid long `usleep` calls.
    nonisolated public static func adaptiveBackoffSleep(attempt: Int, initialUs: useconds_t = 15_000, maxUs: useconds_t = 100_000) {
        let shift = min(max(attempt, 0), 4)
        let delayUs = min(initialUs << shift, maxUs)
        usleep(delayUs)
    }

    nonisolated public static func normalizeLabel(_ raw: String?) -> String {
        guard let raw else { return "" }
        return raw
            .replacingOccurrences(of: "\u{2019}", with: "'")
            .replacingOccurrences(of: "\u{2018}", with: "'")
            .replacingOccurrences(of: "\u{00A0}", with: " ")
            .trimmingCharacters(in: .whitespacesAndNewlines)
            .lowercased()
            .split(whereSeparator: \.isWhitespace)
            .joined(separator: " ")
    }

    nonisolated public static func primaryText(_ title: String?, _ label: String?, _ value: String?) -> String {
        for raw in [title, label, value] {
            if let s = raw?.trimmingCharacters(in: .whitespacesAndNewlines), !s.isEmpty {
                return s
            }
        }
        return ""
    }

    nonisolated public static func writeAtomicFile(_ data: Data, to targetURL: URL, mode: mode_t = 0o600) throws {
        let parent = targetURL.deletingLastPathComponent()
        try FileManager.default.createDirectory(
            at: parent,
            withIntermediateDirectories: true,
            attributes: [.posixPermissions: 0o700]
        )
        let tmpURL = parent.appendingPathComponent(".\(targetURL.lastPathComponent).tmp.\(getpid()).\(UUID().uuidString)")
        let fd = Darwin.open(tmpURL.path, O_WRONLY | O_CREAT | O_EXCL | O_CLOEXEC, mode)
        guard fd >= 0 else {
            throw POSIXError(POSIXErrorCode(rawValue: errno) ?? .EIO)
        }
        var closed = false
        defer {
            if !closed { _ = Darwin.close(fd) }
            try? FileManager.default.removeItem(at: tmpURL)
        }
        try data.withUnsafeBytes { raw in
            guard let base = raw.baseAddress else { return }
            var offset = 0
            while offset < raw.count {
                let n = Darwin.write(fd, base.advanced(by: offset), raw.count - offset)
                if n < 0 {
                    if errno == EINTR { continue }
                    throw POSIXError(POSIXErrorCode(rawValue: errno) ?? .EIO)
                }
                offset += n
            }
        }
        _ = Darwin.fchmod(fd, mode)
        if Darwin.fcntl(fd, F_FULLFSYNC) == -1 {
            _ = Darwin.fsync(fd)
        }
        closed = true
        if Darwin.close(fd) != 0 {
            throw POSIXError(POSIXErrorCode(rawValue: errno) ?? .EIO)
        }
        if Darwin.rename(tmpURL.path, targetURL.path) != 0 {
            throw POSIXError(POSIXErrorCode(rawValue: errno) ?? .EIO)
        }
    }
}

public final class AXInFlightGuard: @unchecked Sendable {
    private let lock = NSLock()
    private var busy = false

    public init() {}

    public func tryAcquire() -> Bool {
        lock.lock()
        defer { lock.unlock() }
        guard !busy else { return false }
        busy = true
        return true
    }

    public func release() {
        lock.lock()
        busy = false
        lock.unlock()
    }
}

/// Minimal `0600` Unix domain socket NDJSON server for sub-millisecond Node <-> Swift IPC.
public final class AXUnixSocketServer: @unchecked Sendable {
    private let socketPath: String
    private let ioTimeoutSeconds: TimeInterval
    private let handler: @Sendable (Data) -> Data
    private let acceptQueue = DispatchQueue(
        label: "io.github.gaofeng21cn.opl-fleet-bridge.ax-uds-accept",
        qos: .userInitiated
    )
    private let workerQueue = DispatchQueue(
        label: "io.github.gaofeng21cn.opl-fleet-bridge.ax-uds-worker",
        qos: .userInitiated,
        attributes: .concurrent
    )
    private var listenFd: Int32 = -1
    private var running = false
    private let lock = NSLock()

    public var isListening: Bool {
        lock.lock()
        defer { lock.unlock() }
        return running && listenFd >= 0
    }

    public init(
        socketPath: String,
        ioTimeoutSeconds: TimeInterval = 5.0,
        handler: @escaping @Sendable (Data) -> Data
    ) {
        self.socketPath = socketPath
        self.ioTimeoutSeconds = max(0.05, ioTimeoutSeconds)
        self.handler = handler
    }

    deinit {
        stop()
    }

    public func start() -> Bool {
        lock.lock()
        defer { lock.unlock() }
        guard !running else { return listenFd >= 0 }

        var addr = sockaddr_un()
        let pathBytes = socketPath.utf8CString
        let maxLen = MemoryLayout.size(ofValue: addr.sun_path)
        guard pathBytes.count <= maxLen else {
            return false
        }

        let parentDir = (socketPath as NSString).deletingLastPathComponent
        if !parentDir.isEmpty {
            try? FileManager.default.createDirectory(
                atPath: parentDir,
                withIntermediateDirectories: true,
                attributes: [.posixPermissions: 0o700]
            )
            _ = Darwin.chmod(parentDir, 0o700)
        }

        // Remove stale regular/socket file safely (never follow symlinks).
        var st = stat()
        if Darwin.lstat(socketPath, &st) == 0 {
            if (st.st_mode & S_IFMT) == S_IFLNK {
                return false
            }
            _ = Darwin.unlink(socketPath)
        }

        let fd = Darwin.socket(AF_UNIX, SOCK_STREAM, 0)
        guard fd >= 0 else { return false }
        _ = Darwin.fcntl(fd, F_SETFD, FD_CLOEXEC)
        // Set SO_NOSIGPIPE on the listening socket so accepted client fds inherit it atomically on macOS
        // even if the peer closes before acceptLoop runs (setsockopt on a peer-closed AF_UNIX fd returns EINVAL).
        var noSigPipe: Int32 = 1
        _ = withUnsafePointer(to: &noSigPipe) { ptr in
            setsockopt(fd, SOL_SOCKET, SO_NOSIGPIPE, ptr, socklen_t(MemoryLayout<Int32>.size))
        }

        addr.sun_family = sa_family_t(AF_UNIX)
        pathBytes.withUnsafeBufferPointer { src in
            withUnsafeMutablePointer(to: &addr.sun_path) { dstPtr in
                let dst = UnsafeMutableRawPointer(dstPtr).assumingMemoryBound(to: CChar.self)
                dst.initialize(from: src.baseAddress!, count: src.count)
            }
        }

        let addrLen = socklen_t(MemoryLayout<sockaddr_un>.size)
        let bindRc = withUnsafePointer(to: &addr) { ptr in
            ptr.withMemoryRebound(to: sockaddr.self, capacity: 1) { sockPtr in
                Darwin.bind(fd, sockPtr, addrLen)
            }
        }
        guard bindRc == 0 else {
            Darwin.close(fd)
            return false
        }
        _ = Darwin.chmod(socketPath, 0o600)
        guard Darwin.listen(fd, 16) == 0 else {
            Darwin.close(fd)
            _ = Darwin.unlink(socketPath)
            return false
        }

        listenFd = fd
        running = true
        acceptQueue.async { [weak self] in
            self?.acceptLoop(fd: fd)
        }
        return true
    }

    public func stop() {
        lock.lock()
        let fd = listenFd
        let wasRunning = running
        listenFd = -1
        running = false
        lock.unlock()

        if fd >= 0 {
            _ = Darwin.shutdown(fd, SHUT_RDWR)
            Darwin.close(fd)
        }
        if wasRunning {
            _ = Darwin.unlink(socketPath)
        }
    }

    private func acceptLoop(fd: Int32) {
        while true {
            var clientAddr = sockaddr()
            var clientLen = socklen_t(MemoryLayout<sockaddr>.size)
            let clientFd = Darwin.accept(fd, &clientAddr, &clientLen)
            if clientFd < 0 {
                if errno == EINTR { continue }
                lock.lock()
                let stillRunning = running
                lock.unlock()
                if !stillRunning { break }
                if errno == EBADF || errno == EINVAL { break }
                usleep(5_000)
                continue
            }
            _ = Darwin.fcntl(clientFd, F_SETFD, FD_CLOEXEC)
            var noSigPipe: Int32 = 1
            _ = withUnsafePointer(to: &noSigPipe) { ptr in
                setsockopt(clientFd, SOL_SOCKET, SO_NOSIGPIPE, ptr, socklen_t(MemoryLayout<Int32>.size))
            }
            let wholeSec = floor(ioTimeoutSeconds)
            var tv = timeval(
                tv_sec: Int(wholeSec),
                tv_usec: __darwin_suseconds_t((ioTimeoutSeconds - wholeSec) * 1_000_000)
            )
            _ = withUnsafePointer(to: &tv) { ptr in
                setsockopt(clientFd, SOL_SOCKET, SO_RCVTIMEO, ptr, socklen_t(MemoryLayout<timeval>.size))
            }
            _ = withUnsafePointer(to: &tv) { ptr in
                setsockopt(clientFd, SOL_SOCKET, SO_SNDTIMEO, ptr, socklen_t(MemoryLayout<timeval>.size))
            }
            workerQueue.async { [handler] in
                Self.handleClient(fd: clientFd, handler: handler)
            }
        }
    }

    private static func handleClient(fd: Int32, handler: @Sendable (Data) -> Data) {
        defer { Darwin.close(fd) }
        var reqData = Data()
        var buf = [UInt8](repeating: 0, count: 4096)
        let maxBytes = 4 * 1024 * 1024
        while reqData.count < maxBytes {
            let n = Darwin.read(fd, &buf, buf.count)
            if n == 0 {
                break
            }
            if n < 0 {
                if errno == EINTR { continue }
                return
            }
            if let nlIndex = buf[0..<n].firstIndex(of: 0x0A) {
                reqData.append(contentsOf: buf[0..<nlIndex])
                break
            }
            reqData.append(contentsOf: buf[0..<n])
        }
        guard !reqData.isEmpty else { return }
        var response = handler(reqData)
        response.append(0x0A)
        response.withUnsafeBytes { raw in
            guard let base = raw.baseAddress else { return }
            var written = 0
            while written < raw.count {
                let n = Darwin.write(fd, base.advanced(by: written), raw.count - written)
                if n <= 0 {
                    if n < 0 && errno == EINTR { continue }
                    break
                }
                written += n
            }
        }
    }
}
#endif
